(() => {
  'use strict';

  /* =========================================================================
     1. LOCALIZATION DICTIONARIES & DUAL THEME PALETTES
     ========================================================================= */
  const PAD_NOTES_BASE = [
    { roman: 'I',    note: 'C3',  freq: 130.81, ratio: 1.0 },
    { roman: 'II',   note: 'G3',  freq: 196.00, ratio: 1.5 },
    { roman: 'III',  note: 'D4',  freq: 293.66, ratio: 2.25 },
    { roman: 'IV',   note: 'A4',  freq: 440.00, ratio: 3.375 },
    { roman: 'V',    note: 'E5',  freq: 659.25, ratio: 5.0 },
    { roman: 'VI',   note: 'B5',  freq: 987.77, ratio: 7.5 },
    { roman: 'VII',  note: 'F#6', freq: 1479.98, ratio: 11.25 },
    { roman: 'VIII', note: 'C#7', freq: 2217.46, ratio: 16.875 }
  ];

  const LOCALES = {
    'EN': {
      dir: 'ltr',
      badge: 'SYNTH-04',
      waves: { sine: 'SINE', fold: 'FOLD', fm: 'FM' },
      audio: 'AUDIO',
      fieldTitle: 'VECTOR FIELD',
      knobsTitle: 'ENCODERS',
      knobs: { cutoff: 'CUTOFF', reso: 'RESO', drive: 'DRIVE' },
      pads: ['I', 'II', 'III', 'IV', 'V', 'VI', 'VII', 'VIII'],
      notes: ['C3', 'G3', 'D4', 'A4', 'E5', 'B5', 'F#6', 'C#7']
    },
    'DE-LONG': {
      dir: 'ltr',
      badge: 'SYNTHESIZER-04',
      waves: { sine: 'SINUSWELLE', fold: 'WELLENFALTUNG', fm: 'FREQUENZMOD' },
      audio: 'KLANGAUSGABE',
      fieldTitle: 'VEKTORFELDINTERFERENZ',
      knobsTitle: 'DREHREGLERBANK',
      knobs: { cutoff: 'GRENZFREQUENZ', reso: 'RESONANZGRAD', drive: 'UEBERSTEUERUNG' },
      pads: ['OBER-I', 'OBER-II', 'OBER-III', 'OBER-IV', 'OBER-V', 'OBER-VI', 'OBER-VII', 'OBER-VIII'],
      notes: ['C3', 'G3', 'D4', 'A4', 'E5', 'H5', 'Fis6', 'Cis7']
    },
    'AR-RTL': {
      dir: 'rtl',
      badge: 'مُركّب-04',
      waves: { sine: 'جيبي', fold: 'طيّ', fm: 'تعديل' },
      audio: 'صوت',
      fieldTitle: 'حقل التداخل',
      knobsTitle: 'وحدة التشفير',
      knobs: { cutoff: 'القطع', reso: 'الرنين', drive: 'التشبع' },
      pads: ['١', '٢', '٣', '٤', '٥', '٦', '٧', '٨'],
      notes: ['دو3', 'صول3', 'ري4', 'لا4', 'مي5', 'سي5', 'فا#6', 'دو#7']
    }
  };

  const REALITY_IDS = ['r1', 'r2', 'r3', 'r4'];
  const REALITY_LABELS = {
    r1: 'R01 DESKTOP',
    r2: 'R02 A11Y',
    r3: 'R03 MOBILE',
    r4: 'R04 CHAOS'
  };

  const KNOB_DEFAULTS = { cutoff: 64, reso: 52, drive: 45 };

  // Theme-aware RGB bases for genuine contrast drain + SVG overlay + Canvas tokens
  const THEME_PALETTES = {
    tungsten: {
      r1Label: 'DESKTOP TUNGSTEN',
      overlay: {
        fault: '#FF5C1A',
        warn: '#F59E0B',
        verify: '#C8FF00',
        accent: '#F5B041',
        badgeBg: '#0D0C0B'
      },
      standard: {
        panelBg: [29, 26, 23],
        btnBg: [36, 32, 28],
        text: [245, 242, 235],
        muted: [163, 155, 143],
        btnText: [245, 242, 235],
        accent: [245, 176, 65],
        accentFg: [13, 12, 11]
      },
      a11y: {
        panelBg: [5, 5, 5],
        btnBg: [0, 0, 0],
        text: [255, 255, 255],
        muted: [240, 240, 240],
        btnText: [255, 255, 255],
        accent: [255, 230, 0],
        accentFg: [0, 0, 0]
      },
      canvasStandard: {
        bg: '#0B0A09',
        grid: 'rgba(163, 155, 143, 0.14)',
        contourPos: '#FF5C1A',
        contourNeg: '#C8FF00',
        contourMid: '#F5B041',
        vector: 'rgba(245, 242, 235, 0.34)',
        tether: '#F5B041',
        tetherGlow: 'rgba(245, 176, 65, 0.24)',
        puckA: '#FF5C1A',
        puckB: '#C8FF00',
        puckF: '#F5B041',
        puckFill: '#171513',
        text: '#F5F2EB',
        pillBg: 'rgba(13, 12, 11, 0.88)'
      },
      canvasA11y: {
        bg: '#000000',
        grid: 'rgba(255, 255, 255, 0.20)',
        contourPos: '#FFFFFF',
        contourNeg: '#FFE600',
        contourMid: '#C8FF00',
        vector: 'rgba(255, 255, 255, 0.58)',
        tether: '#FFE600',
        tetherGlow: 'rgba(255, 230, 0, 0.28)',
        puckA: '#FFFFFF',
        puckB: '#C8FF00',
        puckF: '#FFE600',
        puckFill: '#000000',
        text: '#FFFFFF',
        pillBg: '#000000'
      }
    },
    alabaster: {
      r1Label: 'DESKTOP ALABASTER',
      overlay: {
        fault: '#BE123C',
        warn: '#B45309',
        verify: '#065F46',
        accent: '#1D4ED8',
        badgeBg: '#FFFFFF'
      },
      standard: {
        panelBg: [250, 249, 246],
        btnBg: [239, 236, 230],
        text: [17, 18, 20],
        muted: [84, 88, 94],
        btnText: [17, 18, 20],
        accent: [29, 78, 216],
        accentFg: [255, 255, 255]
      },
      a11y: {
        panelBg: [255, 255, 255],
        btnBg: [255, 255, 255],
        text: [0, 0, 0],
        muted: [17, 17, 17],
        btnText: [0, 0, 0],
        accent: [0, 0, 0],
        accentFg: [255, 255, 255]
      },
      canvasStandard: {
        bg: '#F2F0EA',
        grid: 'rgba(84, 88, 94, 0.18)',
        contourPos: '#BE123C',
        contourNeg: '#065F46',
        contourMid: '#1D4ED8',
        vector: 'rgba(17, 18, 20, 0.34)',
        tether: '#1D4ED8',
        tetherGlow: 'rgba(29, 78, 216, 0.16)',
        puckA: '#BE123C',
        puckB: '#065F46',
        puckF: '#1D4ED8',
        puckFill: '#FFFFFF',
        text: '#111214',
        pillBg: 'rgba(255, 255, 255, 0.92)'
      },
      canvasA11y: {
        bg: '#FFFFFF',
        grid: 'rgba(0, 0, 0, 0.22)',
        contourPos: '#000000',
        contourNeg: '#000000',
        contourMid: '#000000',
        vector: 'rgba(0, 0, 0, 0.62)',
        tether: '#000000',
        tetherGlow: 'rgba(0, 0, 0, 0.14)',
        puckA: '#000000',
        puckB: '#000000',
        puckF: '#000000',
        puckFill: '#FFFFFF',
        text: '#000000',
        pillBg: '#FFFFFF'
      }
    }
  };

  /* =========================================================================
     2. CANONICAL SHARED DETERMINISTIC STATE
     ========================================================================= */
  function createInitialState(theme = 'tungsten') {
    return {
      theme,                  // 'tungsten' | 'alabaster'
      wave: 'sine',           // 'sine' | 'fold' | 'fm'
      audioEnabled: false,
      pucks: {
        A: { x: 0.26, y: 0.42 },
        B: { x: 0.74, y: 0.62 },
        F: { x: 0.50, y: 0.28 }
      },
      knobs: {
        cutoff: KNOB_DEFAULTS.cutoff, // 0..100
        reso: KNOB_DEFAULTS.reso,     // 0..100
        drive: KNOB_DEFAULTS.drive    // 0..100
      },
      pads: [true, false, true, false, true, false, false, true],

      // Chaos compiler parameters
      crushPct: 100,          // 35..100 %
      fontScale: 1.0,         // 1.0..2.4
      locale: 'EN',           // 'EN' | 'DE-LONG' | 'AR-RTL'
      contrastDrain: 0,       // 0..85 %
      corruptionStep: 0,
      xray: false,
      inspectorOpen: false,
      mobileTab: 'r1',
      r3Landscape: false,

      // Reality 04 per-box displacement offsets (dx, dy in px)
      offsets: {
        header: { x: 0, y: 0 },
        field: { x: 0, y: 0 },
        knobs: { x: 0, y: 0 },
        pads: { x: 0, y: 0 }
      }
    };
  }

  let STATE = createInitialState('tungsten');
  let lastViolations = [];
  let lastTotalFaults = 0;
  let verifySweepRaf = null;
  let resizeRaf = null;
  let dragState = null;
  let dragVerifyRaf = null;
  let activePuckDrag = null;
  let activeKnobDrag = null;
  let activePadPaint = null;

  /* =========================================================================
     3. DETERMINISTIC FNV-1a 32-BIT HASH & SEEDED PRNG
     ========================================================================= */
  function fnv1a32(str) {
    let h = 0x811c9dc5;
    for (let i = 0; i < str.length; i++) {
      h ^= str.charCodeAt(i);
      h = Math.imul(h, 0x01000193);
    }
    return '0x' + (h >>> 0).toString(16).toUpperCase().padStart(8, '0');
  }

  function computeStateHash() {
    const canonical = JSON.stringify({
      th: STATE.theme,
      wv: STATE.wave,
      au: STATE.audioEnabled ? 1 : 0,
      pk: {
        A: [Math.round(STATE.pucks.A.x * 1000), Math.round(STATE.pucks.A.y * 1000)],
        B: [Math.round(STATE.pucks.B.x * 1000), Math.round(STATE.pucks.B.y * 1000)],
        F: [Math.round(STATE.pucks.F.x * 1000), Math.round(STATE.pucks.F.y * 1000)]
      },
      kn: STATE.knobs,
      pd: STATE.pads.map(b => b ? 1 : 0).join(''),
      cr: STATE.crushPct,
      fs: Math.round(STATE.fontScale * 100),
      loc: STATE.locale,
      cd: STATE.contrastDrain,
      cs: STATE.corruptionStep,
      r3l: STATE.r3Landscape ? 1 : 0,
      off: STATE.offsets
    });
    return fnv1a32(canonical);
  }

  function mulberry32(seed) {
    let a = seed >>> 0;
    return function() {
      a |= 0;
      a = (a + 0x6D2B79F5) | 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  /* =========================================================================
     4. REAL WCAG 2.1 CONTRAST & ALPHA-COMPOSITED COLOR MATH
     ========================================================================= */
  function lerpRgb(fg, bg, t) {
    return [
      Math.round(fg[0] + (bg[0] - fg[0]) * t),
      Math.round(fg[1] + (bg[1] - fg[1]) * t),
      Math.round(fg[2] + (bg[2] - fg[2]) * t)
    ];
  }

  function rgbStr(arr) {
    return `rgb(${arr[0]}, ${arr[1]}, ${arr[2]})`;
  }

  function parseCssRgb(str) {
    if (!str) return null;
    const m = str.match(/rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)/i);
    if (!m) return null;
    return {
      r: Number(m[1]),
      g: Number(m[2]),
      b: Number(m[3]),
      a: m[4] === undefined ? 1 : Number(m[4])
    };
  }

  function getEffectiveBackground(el) {
    const layers = [];
    let cur = el;
    let base = STATE.theme === 'alabaster'
      ? { r: 244, g: 243, b: 239, a: 1 }
      : { r: 13, g: 12, b: 11, a: 1 };

    while (cur && cur.nodeType === 1) {
      const bg = parseCssRgb(getComputedStyle(cur).backgroundColor);
      if (bg && bg.a > 0) {
        if (bg.a >= 0.999) {
          base = { r: bg.r, g: bg.g, b: bg.b, a: 1 };
          break;
        }
        layers.push(bg);
      }
      cur = cur.parentElement;
    }

    let out = { r: base.r, g: base.g, b: base.b, a: 1 };
    for (let i = layers.length - 1; i >= 0; i--) {
      const src = layers[i];
      const a = src.a;
      out = {
        r: Math.round(src.r * a + out.r * (1 - a)),
        g: Math.round(src.g * a + out.g * (1 - a)),
        b: Math.round(src.b * a + out.b * (1 - a)),
        a: 1
      };
    }
    return out;
  }

  function relLuminance(r, g, b) {
    const lin = [r, g, b].map(v => {
      const s = v / 255;
      return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    });
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2];
  }

  function wcagContrast(c1, c2) {
    const l1 = relLuminance(c1.r, c1.g, c1.b);
    const l2 = relLuminance(c2.r, c2.g, c2.b);
    return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05);
  }

  /* =========================================================================
     5. SYNTH-04 HARMONIC MATH & OPT-IN WEB AUDIO ENGINE (ZERO IDLE NOISE)
     ========================================================================= */
  function cutoffHz(val) {
    return Math.round(120 * Math.pow(100, val / 100));
  }

  function formatCutoff(val) {
    const hz = cutoffHz(val);
    return hz >= 1000 ? `${(hz / 1000).toFixed(1)}k` : `${hz}Hz`;
  }

  function formatReso(val) {
    return `${Math.round(val)}%`;
  }

  function formatDrive(val) {
    return `${(1 + (val / 100) * 7).toFixed(1)}x`;
  }

  function computeHarmonicTelemetry() {
    const pA = STATE.pucks.A;
    const pB = STATE.pucks.B;
    const pF = STATE.pucks.F;
    const distAB = Math.hypot(pB.x - pA.x, pB.y - pA.y);
    const distAF = Math.hypot(pF.x - pA.x, pF.y - pA.y);
    const distBF = Math.hypot(pF.x - pB.x, pF.y - pB.y);
    const activePads = STATE.pads.reduce((acc, on) => acc + (on ? 1 : 0), 0);

    const waveBias = STATE.wave === 'fm' ? 1.18 : STATE.wave === 'fold' ? 1.08 : 1.0;
    const baseHz = Math.round((140 + pA.x * 360 + (1 - pA.y) * 180 + activePads * 12) * waveBias);
    const phaseIdx = (1.1 + distAB * 3.2 + (STATE.knobs.reso / 100) * 1.4 + activePads * 0.12).toFixed(1);

    return {
      baseHz,
      phaseIdx,
      distAB,
      distAF,
      distBF,
      activePads
    };
  }

  const AudioEngine = (() => {
    let ctx = null;
    let liveVoice = null;

    function ensureContext() {
      if (!STATE.audioEnabled) return null;
      if (!ctx) {
        const Ctor = window.AudioContext || window.webkitAudioContext;
        if (!Ctor) return null;
        ctx = new Ctor();
      }
      if (ctx.state === 'suspended') {
        ctx.resume().catch(() => {});
      }
      return ctx;
    }

    function makeFoldCurve(amount) {
      const n = 256;
      const curve = new Float32Array(n);
      const k = 1 + amount * 6;
      for (let i = 0; i < n; i++) {
        const x = (i * 2) / n - 1;
        curve[i] = Math.sin(x * Math.PI * k * 0.65);
      }
      return curve;
    }

    function startContinuousVoice() {
      const ac = ensureContext();
      if (!ac) return;
      stopContinuousVoice();

      const now = ac.currentTime;
      const oscA = ac.createOscillator();
      const oscB = ac.createOscillator();
      const fmGain = ac.createGain();
      const shaper = ac.createWaveShaper();
      const filter = ac.createBiquadFilter();
      const master = ac.createGain();

      oscA.type = STATE.wave === 'fold' ? 'triangle' : 'sine';
      oscB.type = STATE.wave === 'fm' ? 'sine' : 'triangle';

      filter.type = 'lowpass';
      master.gain.setValueAtTime(0.0001, now);
      master.gain.exponentialRampToValueAtTime(0.11, now + 0.025);

      if (STATE.wave === 'fm') {
        oscB.connect(fmGain);
        fmGain.connect(oscA.frequency);
        oscA.connect(filter);
      } else if (STATE.wave === 'fold') {
        shaper.curve = makeFoldCurve(STATE.knobs.drive / 100);
        oscA.connect(shaper);
        oscB.connect(shaper);
        shaper.connect(filter);
      } else {
        oscA.connect(filter);
        oscB.connect(filter);
      }

      filter.connect(master);
      master.connect(ac.destination);

      liveVoice = { oscA, oscB, fmGain, shaper, filter, master };
      updateContinuousVoice();
      oscA.start(now);
      oscB.start(now);
    }

    function updateContinuousVoice() {
      if (!liveVoice || !ctx || !STATE.audioEnabled) return;
      const now = ctx.currentTime;
      const pA = STATE.pucks.A;
      const pB = STATE.pucks.B;
      const pF = STATE.pucks.F;

      const freqA = 110 + pA.x * 440 + (1 - pA.y) * 160;
      const freqB = 110 + pB.x * 520 + (1 - pB.y) * 180;
      const filtHz = Math.max(120, Math.min(12000, cutoffHz(STATE.knobs.cutoff) * (0.45 + pF.x * 1.1)));
      const qVal = 0.7 + (STATE.knobs.reso / 100) * 14 * (0.5 + (1 - pF.y) * 0.8);

      liveVoice.oscA.frequency.setTargetAtTime(freqA, now, 0.015);
      liveVoice.oscB.frequency.setTargetAtTime(freqB, now, 0.015);
      liveVoice.fmGain.gain.setTargetAtTime(40 + (STATE.knobs.drive / 100) * 340, now, 0.015);
      liveVoice.filter.frequency.setTargetAtTime(filtHz, now, 0.015);
      liveVoice.filter.Q.setTargetAtTime(qVal, now, 0.015);
    }

    function stopContinuousVoice() {
      if (!liveVoice || !ctx) {
        liveVoice = null;
        return;
      }
      const v = liveVoice;
      liveVoice = null;
      const now = ctx.currentTime;
      try {
        v.master.gain.cancelScheduledValues(now);
        v.master.gain.setValueAtTime(Math.max(0.0001, v.master.gain.value), now);
        v.master.gain.exponentialRampToValueAtTime(0.0001, now + 0.055);
        v.oscA.stop(now + 0.065);
        v.oscB.stop(now + 0.065);
      } catch (_) {}
    }

    function playPluck(freq, isOn) {
      const ac = ensureContext();
      if (!ac) return;
      const now = ac.currentTime;
      const osc = ac.createOscillator();
      const mod = ac.createOscillator();
      const modGain = ac.createGain();
      const filter = ac.createBiquadFilter();
      const gain = ac.createGain();

      osc.type = STATE.wave === 'fold' ? 'sawtooth' : 'triangle';
      const targetFreq = isOn ? freq : freq * 0.5;
      osc.frequency.setValueAtTime(targetFreq, now);

      filter.type = 'lowpass';
      filter.frequency.setValueAtTime(Math.max(220, cutoffHz(STATE.knobs.cutoff)), now);
      filter.Q.setValueAtTime(1 + (STATE.knobs.reso / 100) * 8, now);

      gain.gain.setValueAtTime(0.0001, now);
      gain.gain.exponentialRampToValueAtTime(isOn ? 0.12 : 0.05, now + 0.008);
      gain.gain.exponentialRampToValueAtTime(0.0001, now + 0.24);

      if (STATE.wave === 'fm') {
        mod.frequency.setValueAtTime(targetFreq * 2.0, now);
        modGain.gain.setValueAtTime(30 + STATE.knobs.drive * 2.2, now);
        mod.connect(modGain);
        modGain.connect(osc.frequency);
        mod.start(now);
        mod.stop(now + 0.26);
      }

      osc.connect(filter);
      filter.connect(gain);
      gain.connect(ac.destination);
      osc.start(now);
      osc.stop(now + 0.26);
    }

    function muteAll() {
      stopContinuousVoice();
      if (ctx && ctx.state === 'running') {
        ctx.suspend().catch(() => {});
      }
    }

    return {
      ensureContext,
      startContinuousVoice,
      updateContinuousVoice,
      stopContinuousVoice,
      playPluck,
      muteAll
    };
  })();

  /* =========================================================================
     6. CUSTOM SVG ROTARY ENCODER GEOMETRY
     ========================================================================= */
  function polarToXY(cx, cy, r, deg) {
    const rad = ((deg - 90) * Math.PI) / 180;
    return [cx + r * Math.cos(rad), cy + r * Math.sin(rad)];
  }

  function describeArc(cx, cy, r, startDeg, endDeg) {
    const [x1, y1] = polarToXY(cx, cy, r, startDeg);
    const [x2, y2] = polarToXY(cx, cy, r, endDeg);
    const largeArc = Math.abs(endDeg - startDeg) > 180 ? 1 : 0;
    return `M ${x1.toFixed(2)} ${y1.toFixed(2)} A ${r} ${r} 0 ${largeArc} 1 ${x2.toFixed(2)} ${y2.toFixed(2)}`;
  }

  function buildKnobTicksSvg() {
    const ticks = [];
    for (let i = 0; i <= 10; i++) {
      const deg = -135 + i * 27;
      const [x1, y1] = polarToXY(26, 26, 20.5, deg);
      const [x2, y2] = polarToXY(26, 26, 23.8, deg);
      ticks.push(`<line x1="${x1.toFixed(1)}" y1="${y1.toFixed(1)}" x2="${x2.toFixed(1)}" y2="${y2.toFixed(1)}" stroke="var(--r-border)" stroke-width="${i % 5 === 0 ? 1.4 : 0.9}" stroke-linecap="round"/>`);
    }
    return ticks.join('');
  }

  const KNOB_TICKS_SVG = buildKnobTicksSvg();
  const KNOB_BG_ARC = describeArc(26, 26, 17.5, -135, 135);

  function buildKnobMarkup(key, labelText, initialReadout) {
    return `
      <div class="knob-unit" role="slider" tabindex="0"
           data-knob="${key}" data-ctrl="knob-${key}"
           aria-label="${labelText}" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${KNOB_DEFAULTS[key]}">
        <svg class="knob-svg" viewBox="0 0 52 52" aria-hidden="true">
          ${KNOB_TICKS_SVG}
          <path d="${KNOB_BG_ARC}" fill="none" stroke="var(--r-border)" stroke-width="2.6" stroke-linecap="round"/>
          <path data-knob-arc="${key}" d="" fill="none" stroke="var(--r-accent)" stroke-width="2.8" stroke-linecap="round"/>
          <circle cx="26" cy="26" r="12.5" fill="var(--r-btn-bg)" stroke="var(--r-border)" stroke-width="1.4"/>
          <circle cx="26" cy="26" r="9.6" fill="none" stroke="var(--r-border)" stroke-width="0.8" stroke-dasharray="1.6 2.1"/>
          <g data-knob-needle="${key}" transform="rotate(0 26 26)">
            <line x1="26" y1="26" x2="26" y2="15.2" stroke="var(--r-verify)" stroke-width="2.2" stroke-linecap="round"/>
            <circle cx="26" cy="26" r="2.2" fill="var(--r-text)"/>
          </g>
        </svg>
        <div class="knob-meta">
          <span class="knob-label" data-clip-check data-contrast-check data-i18n="knob.${key}">${labelText}</span>
          <span class="knob-val" data-bind="knobVal.${key}" data-contrast-check>${initialReadout}</span>
        </div>
      </div>
    `;
  }

  /* =========================================================================
     7. BUILD SHARED SYNTH-04 INSTRUMENT DOM INSIDE ALL 4 REALITIES
     ========================================================================= */
  function buildAppMarkup(rid) {
    const padsHtml = PAD_NOTES_BASE.map((p, idx) => `
      <button type="button" class="pad-btn" data-pad="${idx}" data-ctrl="pad-${idx}"
              aria-pressed="${STATE.pads[idx] ? 'true' : 'false'}"
              data-clip-check data-clip-label="pad-${idx}" data-contrast-check>
        <span class="pad-left">
          <span class="pad-led" aria-hidden="true"></span>
          <span class="pad-idx" data-i18n="pad.${idx}">${p.roman}</span>
        </span>
        <span class="pad-note" data-i18n="note.${idx}" data-contrast-check>${p.note}</span>
      </button>
    `).join('');

    return `
      <div class="box-card synth-header" data-box="header" data-card-id="header">
        <div class="synth-id-group">
          <span class="synth-dot" data-bind="audioDot" aria-hidden="true"></span>
          <span class="synth-badge" data-clip-check data-clip-label="synth-badge" data-contrast-check data-i18n="badge">SYNTH-04</span>
          <span class="harmonic-readout" data-bind="harmonicReadout" data-clip-check data-clip-label="harmonic-readout" data-contrast-check>432 Hz · 3.2φ</span>
        </div>
        <div class="header-ctrls">
          <div class="seg-group" role="tablist" aria-label="Waveform mode">
            <button type="button" class="seg-btn" role="tab" data-ctrl="wave-sine" data-action="wave" data-val="sine" data-clip-check data-contrast-check data-i18n="wave.sine">SINE</button>
            <button type="button" class="seg-btn" role="tab" data-ctrl="wave-fold" data-action="wave" data-val="fold" data-clip-check data-contrast-check data-i18n="wave.fold">FOLD</button>
            <button type="button" class="seg-btn" role="tab" data-ctrl="wave-fm" data-action="wave" data-val="fm" data-clip-check data-contrast-check data-i18n="wave.fm">FM</button>
          </div>
          <button type="button" class="audio-btn" data-ctrl="btn-audio" data-action="audio" aria-pressed="false" data-clip-check data-clip-label="btn-audio" data-contrast-check>
            <span class="audio-led" aria-hidden="true"></span>
            <span data-i18n="audio">AUDIO</span>
          </button>
        </div>
      </div>

      <div class="synth-main-grid">
        <div class="box-card" data-box="field" data-card-id="field">
          <div class="mod-head">
            <span class="mod-title" data-clip-check data-contrast-check data-i18n="fieldTitle">VECTOR FIELD</span>
            <span class="mod-readout" data-bind="fieldDelta" data-contrast-check>Δ 0.52 · 4P</span>
          </div>
          <div class="field-wrap">
            <canvas class="field-canvas" data-field-canvas="${rid}" aria-label="Interactive 2D spatial harmonic interference field"></canvas>
          </div>
        </div>

        <div class="box-card" data-box="knobs" data-card-id="knobs">
          <div class="mod-head">
            <span class="mod-title" data-clip-check data-contrast-check data-i18n="knobsTitle">ENCODERS</span>
            <span class="mod-readout" data-bind="waveTag" data-contrast-check>SINE</span>
          </div>
          <div class="knobs-rack">
            ${buildKnobMarkup('cutoff', 'CUTOFF', formatCutoff(KNOB_DEFAULTS.cutoff))}
            ${buildKnobMarkup('reso', 'RESO', formatReso(KNOB_DEFAULTS.reso))}
            ${buildKnobMarkup('drive', 'DRIVE', formatDrive(KNOB_DEFAULTS.drive))}
          </div>
        </div>
      </div>

      <div class="box-card pads-card" data-box="pads" data-card-id="pads">
        <div class="pads-grid" role="group" aria-label="Harmonic partial pad matrix">
          ${padsHtml}
        </div>
      </div>
    `;
  }

  function buildGhostCursorSvg() {
    return `
      <svg width="18" height="18" viewBox="0 0 18 18" fill="none">
        <circle cx="9" cy="9" r="5.5" stroke="var(--accent)" stroke-width="1.3" stroke-opacity="0.9"/>
        <line x1="9" y1="0.5" x2="9" y2="5" stroke="var(--accent)" stroke-width="1.3"/>
        <line x1="9" y1="13" x2="9" y2="17.5" stroke="var(--accent)" stroke-width="1.3"/>
        <line x1="0.5" y1="9" x2="5" y2="9" stroke="var(--accent)" stroke-width="1.3"/>
        <line x1="13" y1="9" x2="17.5" y2="9" stroke="var(--accent)" stroke-width="1.3"/>
        <circle cx="9" cy="9" r="1.5" fill="var(--verify)"/>
      </svg>
    `;
  }

  function initRealities() {
    REALITY_IDS.forEach(rid => {
      document.getElementById(`frame-${rid}`).innerHTML = buildAppMarkup(rid);
      document.getElementById(`cursor-${rid}`).innerHTML = buildGhostCursorSvg();
    });
  }

  function setSliderIfIdle(el, target) {
    if (document.activeElement !== el && Number(el.value) !== target) {
      el.value = target;
    }
  }

  /* =========================================================================
     8. LIVE 2D SPATIAL VECTOR & INTERFERENCE FIELD CANVAS RENDERER
     ========================================================================= */
  function evalFieldPotential(nx, ny, params) {
    const { pA, pB, pF, kWave, resoN, driveN, wave, padHarmonics } = params;
    const dA = Math.hypot(nx - pA.x, ny - pA.y);
    const dB = Math.hypot(nx - pB.x, ny - pB.y);
    const dF = Math.hypot(nx - pF.x, ny - pF.y);

    // Filter core resonance lens
    const lens = Math.exp(-dF * dF * (5.5 + resoN * 9.0));
    const phaseShift = lens * (1.4 + resoN * 2.6);

    let vA = Math.sin(dA * kWave - phaseShift) / (1 + dA * 1.6);
    let vB = Math.sin(dB * kWave * 1.12 + phaseShift) / (1 + dB * 1.6);

    if (wave === 'fold') {
      const fGain = 1.4 + driveN * 1.8;
      vA = Math.sin(vA * Math.PI * fGain);
      vB = Math.sin(vB * Math.PI * fGain);
    } else if (wave === 'fm') {
      const modIdx = 1.6 + driveN * 3.4;
      vA = Math.sin(dA * kWave + modIdx * Math.sin(dB * kWave * 1.35)) / (1 + dA * 1.4);
      vB = Math.cos(dB * kWave - modIdx * 0.5 * lens) / (1 + dB * 1.5);
    }

    // Active harmonic pads contribute standing-wave interference rings
    let padWave = 0;
    for (let i = 0; i < padHarmonics.length; i++) {
      const h = padHarmonics[i];
      padWave += Math.sin((dA + dB) * (4.5 + h * 1.8) - dF * 3.2) * 0.14;
    }

    return (vA + vB + padWave) * (1 + lens * (0.45 + resoN * 0.65));
  }

  function renderFieldCanvas(rid) {
    const canvas = document.querySelector(`[data-field-canvas="${rid}"]`);
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    if (rect.width < 4 || rect.height < 4) return;

    const dpr = Math.min(2, window.devicePixelRatio || 1);
    const pw = Math.max(1, Math.round(rect.width * dpr));
    const ph = Math.max(1, Math.round(rect.height * dpr));
    if (canvas.width !== pw || canvas.height !== ph) {
      canvas.width = pw;
      canvas.height = ph;
    }

    const ctx = canvas.getContext('2d');
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    const w = rect.width;
    const h = rect.height;

    const themeSpec = THEME_PALETTES[STATE.theme];
    const pal = rid === 'r2' ? themeSpec.canvasA11y : themeSpec.canvasStandard;
    const isA11y = rid === 'r2';

    // 1) Background
    ctx.fillStyle = pal.bg;
    ctx.fillRect(0, 0, w, h);

    // 2) Subtle calibrated drafting reticle grid
    ctx.strokeStyle = pal.grid;
    ctx.lineWidth = 1;
    const gxStep = Math.max(18, Math.round(w / 10));
    const gyStep = Math.max(16, Math.round(h / 6));
    ctx.beginPath();
    for (let x = gxStep; x < w; x += gxStep) {
      ctx.moveTo(x + 0.5, 0);
      ctx.lineTo(x + 0.5, h);
    }
    for (let y = gyStep; y < h; y += gyStep) {
      ctx.moveTo(0, y + 0.5);
      ctx.lineTo(w, y + 0.5);
    }
    ctx.stroke();

    // Precompute field parameters
    const padHarmonics = [];
    for (let i = 0; i < STATE.pads.length; i++) {
      if (STATE.pads[i]) padHarmonics.push(i + 1);
    }
    const params = {
      pA: STATE.pucks.A,
      pB: STATE.pucks.B,
      pF: STATE.pucks.F,
      kWave: 11 + (STATE.knobs.cutoff / 100) * 18,
      resoN: STATE.knobs.reso / 100,
      driveN: STATE.knobs.drive / 100,
      wave: STATE.wave,
      padHarmonics
    };

    // 3) Evaluate scalar field on coarse grid & draw marching-squares isoline contours
    const cols = w < 190 ? 18 : 26;
    const rows = h < 90 ? 10 : 15;
    const grid = new Float32Array((cols + 1) * (rows + 1));

    for (let r = 0; r <= rows; r++) {
      const ny = r / rows;
      for (let c = 0; c <= cols; c++) {
        const nx = c / cols;
        grid[r * (cols + 1) + c] = evalFieldPotential(nx, ny, params);
      }
    }

    const levels = [
      { v: -0.75, color: pal.contourNeg, alpha: isA11y ? 0.9 : 0.42, lw: isA11y ? 1.2 : 1.0 },
      { v: -0.28, color: pal.contourNeg, alpha: isA11y ? 0.7 : 0.28, lw: 0.9 },
      { v:  0.22, color: pal.contourMid, alpha: isA11y ? 0.85 : 0.34, lw: 0.95 },
      { v:  0.65, color: pal.contourPos, alpha: isA11y ? 1.0 : 0.62, lw: isA11y ? 1.5 : 1.25 }
    ];

    const cw = w / cols;
    const ch = h / rows;

    for (let li = 0; li < levels.length; li++) {
      const lv = levels[li];
      ctx.strokeStyle = lv.color;
      ctx.globalAlpha = lv.alpha;
      ctx.lineWidth = lv.lw;
      ctx.beginPath();

      for (let r = 0; r < rows; r++) {
        const y0 = r * ch;
        const y1 = y0 + ch;
        const rowOff = r * (cols + 1);
        const nextOff = (r + 1) * (cols + 1);

        for (let c = 0; c < cols; c++) {
          const v00 = grid[rowOff + c] - lv.v;
          const v10 = grid[rowOff + c + 1] - lv.v;
          const v11 = grid[nextOff + c + 1] - lv.v;
          const v01 = grid[nextOff + c] - lv.v;

          const mask = (v00 > 0 ? 1 : 0) | (v10 > 0 ? 2 : 0) | (v11 > 0 ? 4 : 0) | (v01 > 0 ? 8 : 0);
          if (mask === 0 || mask === 15) continue;

          const x0 = c * cw;
          const x1 = x0 + cw;

          const pts = [];
          if ((v00 > 0) !== (v10 > 0)) {
            const t = v00 / (v00 - v10);
            pts.push([x0 + t * cw, y0]);
          }
          if ((v10 > 0) !== (v11 > 0)) {
            const t = v10 / (v10 - v11);
            pts.push([x1, y0 + t * ch]);
          }
          if ((v11 > 0) !== (v01 > 0)) {
            const t = v01 / (v01 - v11);
            pts.push([x0 + t * cw, y1]);
          }
          if ((v01 > 0) !== (v00 > 0)) {
            const t = v00 / (v00 - v01);
            pts.push([x0, y0 + t * ch]);
          }

          if (pts.length >= 2) {
            ctx.moveTo(pts[0][0], pts[0][1]);
            ctx.lineTo(pts[1][0], pts[1][1]);
            if (pts.length === 4) {
              ctx.moveTo(pts[2][0], pts[2][1]);
              ctx.lineTo(pts[3][0], pts[3][1]);
            }
          }
        }
      }
      ctx.stroke();
    }
    ctx.globalAlpha = 1;

    // 4) Directional Vector Reticle Needles
    const vCols = w < 190 ? 6 : 9;
    const vRows = h < 90 ? 4 : 5;
    const eps = 0.018;
    const arrowScale = (w < 190 ? 5.5 : 7.5) * (0.75 + params.driveN * 0.55);

    ctx.strokeStyle = pal.vector;
    ctx.lineWidth = 1;
    ctx.beginPath();
    for (let r = 1; r <= vRows; r++) {
      const ny = r / (vRows + 1);
      const py = ny * h;
      for (let c = 1; c <= vCols; c++) {
        const nx = c / (vCols + 1);
        const px = nx * w;
        const gx = evalFieldPotential(nx + eps, ny, params) - evalFieldPotential(nx - eps, ny, params);
        const gy = evalFieldPotential(nx, ny + eps, params) - evalFieldPotential(nx, ny - eps, params);
        const mag = Math.hypot(gx, gy) + 1e-4;
        const ux = (gx / mag) * arrowScale;
        const uy = (gy / mag) * arrowScale;
        ctx.moveTo(px - ux * 0.45, py - uy * 0.45);
        ctx.lineTo(px + ux * 0.55, py + uy * 0.55);
      }
    }
    ctx.stroke();

    // 5) Glowing Bezier Patch Tethers between A, B, F
    const ax = params.pA.x * w, ay = params.pA.y * h;
    const bx = params.pB.x * w, by = params.pB.y * h;
    const fx = params.pF.x * w, fy = params.pF.y * h;

    const drawTether = (x1, y1, x2, y2, distVal, showPill) => {
      const mx = (x1 + x2) * 0.5;
      const my = (y1 + y2) * 0.5;
      const dx = x2 - x1;
      const dy = y2 - y1;
      const cx = mx - dy * 0.14;
      const cy = my + dx * 0.14;

      ctx.save();
      ctx.strokeStyle = pal.tetherGlow;
      ctx.lineWidth = 4.5;
      ctx.beginPath();
      ctx.moveTo(x1, y1);
      ctx.quadraticCurveTo(cx, cy, x2, y2);
      ctx.stroke();

      ctx.strokeStyle = pal.tether;
      ctx.lineWidth = isA11y ? 1.8 : 1.3;
      ctx.setLineDash([4, 3]);
      ctx.beginPath();
      ctx.moveTo(x1, y1);
      ctx.quadraticCurveTo(cx, cy, x2, y2);
      ctx.stroke();
      ctx.restore();

      if (showPill && w >= 165) {
        const label = `Δ${distVal.toFixed(2)}`;
        const lx = 0.25 * x1 + 0.5 * cx + 0.25 * x2;
        const ly = 0.25 * y1 + 0.5 * cy + 0.25 * y2;
        ctx.font = '700 8.5px "JetBrains Mono", monospace';
        const tw = ctx.measureText(label).width;
        const pwBox = tw + 6;
        const phBox = 12;
        ctx.fillStyle = pal.pillBg;
        ctx.fillRect(lx - pwBox / 2, ly - phBox / 2, pwBox, phBox);
        ctx.strokeStyle = pal.tether;
        ctx.lineWidth = 0.8;
        ctx.strokeRect(lx - pwBox / 2, ly - phBox / 2, pwBox, phBox);
        ctx.fillStyle = pal.text;
        ctx.textAlign = 'center';
        ctx.textBaseline = 'middle';
        ctx.fillText(label, lx, ly + 0.5);
      }
    };

    const dAB = Math.hypot(params.pB.x - params.pA.x, params.pB.y - params.pA.y);
    const dAF = Math.hypot(params.pF.x - params.pA.x, params.pF.y - params.pA.y);
    const dBF = Math.hypot(params.pF.x - params.pB.x, params.pF.y - params.pB.y);

    drawTether(ax, ay, bx, by, dAB, true);
    drawTether(ax, ay, fx, fy, dAF, false);
    drawTether(bx, by, fx, fy, dBF, false);

    // 6) Active puck full coordinate crosshairs
    if (activePuckDrag) {
      const p = STATE.pucks[activePuckDrag.puckId];
      const px = p.x * w;
      const py = p.y * h;
      ctx.save();
      ctx.strokeStyle = pal.tether;
      ctx.globalAlpha = 0.55;
      ctx.lineWidth = 1;
      ctx.setLineDash([2, 3]);
      ctx.beginPath();
      ctx.moveTo(px, 0); ctx.lineTo(px, h);
      ctx.moveTo(0, py); ctx.lineTo(w, py);
      ctx.stroke();
      ctx.restore();
    }

    // 7) Draw 3 Machined Attractor Pucks (A, B, F)
    const pucksSpec = [
      { id: 'A', x: ax, y: ay, color: pal.puckA },
      { id: 'B', x: bx, y: by, color: pal.puckB },
      { id: 'F', x: fx, y: fy, color: pal.puckF }
    ];
    const puckR = w < 190 ? 8.5 : 10.5;

    pucksSpec.forEach(pk => {
      const isDragged = activePuckDrag && activePuckDrag.puckId === pk.id;

      // Outer resonance halo
      ctx.beginPath();
      ctx.arc(pk.x, pk.y, puckR + (isDragged ? 5.5 : 3.2), 0, Math.PI * 2);
      ctx.strokeStyle = pk.color;
      ctx.globalAlpha = isDragged ? 0.9 : 0.38;
      ctx.lineWidth = isDragged ? 1.8 : 1.1;
      ctx.stroke();
      ctx.globalAlpha = 1;

      // Machined puck body
      ctx.beginPath();
      ctx.arc(pk.x, pk.y, puckR, 0, Math.PI * 2);
      ctx.fillStyle = pal.puckFill;
      ctx.fill();
      ctx.strokeStyle = pk.color;
      ctx.lineWidth = isA11y ? 2.2 : 1.8;
      ctx.stroke();

      // Label
      ctx.fillStyle = pal.text;
      ctx.font = `700 ${w < 190 ? 8.5 : 9.5}px "JetBrains Mono", monospace`;
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText(pk.id, pk.x, pk.y + 0.5);
    });
  }

  function renderAllCanvases() {
    REALITY_IDS.forEach(renderFieldCanvas);
  }

  /* =========================================================================
     9. SYNCHRONOUS RENDER ACROSS ALL 4 REALITIES (SAME FRAME)
     ========================================================================= */
  function renderAllRealities() {
    const themeSpec = THEME_PALETTES[STATE.theme];
    document.documentElement.setAttribute('data-theme', STATE.theme);
    document.getElementById('r1ThemeLabel').textContent = themeSpec.r1Label;
    document.querySelectorAll('[data-theme-opt]').forEach(el => {
      el.classList.toggle('active', el.dataset.themeOpt === STATE.theme);
    });

    // Mobile tab active state
    document.querySelectorAll('[data-mobile-tab]').forEach(tab => {
      const isAct = tab.dataset.mobileTab === STATE.mobileTab;
      tab.classList.toggle('active', isAct);
      tab.setAttribute('aria-selected', String(isAct));
    });
    REALITY_IDS.forEach(rid => {
      document.getElementById(`pane-${rid}`).classList.toggle('mobile-active', rid === STATE.mobileTab);
    });

    const loc = LOCALES[STATE.locale];
    const harm = computeHarmonicTelemetry();
    const drainT = (STATE.contrastDrain / 100) * 0.92;

    // Precompute knob SVG paths & angles
    const knobSpecs = [
      { key: 'cutoff', val: STATE.knobs.cutoff, text: formatCutoff(STATE.knobs.cutoff) },
      { key: 'reso',   val: STATE.knobs.reso,   text: formatReso(STATE.knobs.reso) },
      { key: 'drive',  val: STATE.knobs.drive,  text: formatDrive(STATE.knobs.drive) }
    ];

    REALITY_IDS.forEach(rid => {
      const frame = document.getElementById(`frame-${rid}`);
      const pal = rid === 'r2' ? themeSpec.a11y : themeSpec.standard;

      frame.setAttribute('dir', loc.dir);
      frame.style.setProperty('--r-font-scale', STATE.fontScale.toFixed(2));

      // Crush width & Reality 03 adaptive orientation
      if (rid === 'r3') {
        frame.classList.toggle('is-landscape', STATE.r3Landscape);
        const baseW = STATE.r3Landscape ? 520 : 316;
        const mobileW = Math.round(baseW * (STATE.crushPct / 100));
        frame.style.width = `${mobileW}px`;
      } else {
        frame.style.width = `${STATE.crushPct}%`;
      }

      // Contrast drain via genuine RGB interpolation against active theme palette
      const drainedText = lerpRgb(pal.text, pal.panelBg, drainT);
      const drainedMuted = lerpRgb(pal.muted, pal.panelBg, drainT);
      const drainedBtnText = lerpRgb(pal.btnText, pal.btnBg, drainT);
      const drainedAccentFg = lerpRgb(pal.accentFg, pal.accent, drainT);

      frame.style.setProperty('--r-text', rgbStr(drainedText));
      frame.style.setProperty('--r-muted', rgbStr(drainedMuted));
      frame.style.setProperty('--r-btn-text', rgbStr(drainedBtnText));
      frame.style.setProperty('--r-accent-fg', rgbStr(drainedAccentFg));

      // Localized strings
      frame.querySelector('[data-i18n="badge"]').textContent = loc.badge;
      frame.querySelector('[data-i18n="wave.sine"]').textContent = loc.waves.sine;
      frame.querySelector('[data-i18n="wave.fold"]').textContent = loc.waves.fold;
      frame.querySelector('[data-i18n="wave.fm"]').textContent = loc.waves.fm;
      frame.querySelector('[data-i18n="audio"]').textContent = loc.audio;
      frame.querySelector('[data-i18n="fieldTitle"]').textContent = loc.fieldTitle;
      frame.querySelector('[data-i18n="knobsTitle"]').textContent = loc.knobsTitle;
      frame.querySelector('[data-i18n="knob.cutoff"]').textContent = loc.knobs.cutoff;
      frame.querySelector('[data-i18n="knob.reso"]').textContent = loc.knobs.reso;
      frame.querySelector('[data-i18n="knob.drive"]').textContent = loc.knobs.drive;

      // Live header & module readouts
      frame.querySelector('[data-bind="harmonicReadout"]').textContent = `${harm.baseHz} Hz · ${harm.phaseIdx}φ`;
      frame.querySelector('[data-bind="fieldDelta"]').textContent = `Δ ${harm.distAB.toFixed(2)} · ${harm.activePads}P`;
      frame.querySelector('[data-bind="waveTag"]').textContent = loc.waves[STATE.wave];
      frame.querySelector('[data-bind="audioDot"]').classList.toggle('audio-live', STATE.audioEnabled);

      // Wave buttons
      frame.querySelectorAll('[data-action="wave"]').forEach(btn => {
        const active = btn.dataset.val === STATE.wave;
        btn.classList.toggle('active', active);
        btn.setAttribute('aria-selected', String(active));
      });

      // Audio toggle
      const audioBtn = frame.querySelector('[data-action="audio"]');
      audioBtn.classList.toggle('active', STATE.audioEnabled);
      audioBtn.setAttribute('aria-pressed', String(STATE.audioEnabled));

      // Rotary encoders
      knobSpecs.forEach(ks => {
        const norm = ks.val / 100;
        const endDeg = -135 + norm * 270;
        const arcEl = frame.querySelector(`[data-knob-arc="${ks.key}"]`);
        const needleEl = frame.querySelector(`[data-knob-needle="${ks.key}"]`);
        const valEl = frame.querySelector(`[data-bind="knobVal.${ks.key}"]`);
        const unitEl = frame.querySelector(`[data-knob="${ks.key}"]`);

        arcEl.setAttribute('d', norm > 0.005 ? describeArc(26, 26, 17.5, -135, endDeg) : '');
        needleEl.setAttribute('transform', `rotate(${endDeg.toFixed(1)} 26 26)`);
        valEl.textContent = ks.text;
        unitEl.setAttribute('aria-valuenow', String(Math.round(ks.val)));
      });

      // 8-pad tactile matrix
      for (let i = 0; i < 8; i++) {
        const pad = frame.querySelector(`[data-pad="${i}"]`);
        pad.setAttribute('aria-pressed', String(STATE.pads[i]));
        pad.querySelector(`[data-i18n="pad.${i}"]`).textContent = loc.pads[i];
        pad.querySelector(`[data-i18n="note.${i}"]`).textContent = loc.notes[i];
      }

      // Reality 04 displacements
      if (rid === 'r4') {
        frame.querySelectorAll('[data-card-id]').forEach(card => {
          const off = STATE.offsets[card.dataset.cardId] || { x: 0, y: 0 };
          card.style.transform = (off.x === 0 && off.y === 0) ? '' : `translate(${off.x}px, ${off.y}px)`;
        });
      }
    });

    // Render all 4 synchronized 2D vector field canvases on the same frame
    renderAllCanvases();

    // Update bottom hardware readouts (guarded slider writes)
    const lblCrush = document.getElementById('lblCrush');
    lblCrush.textContent = `${STATE.crushPct}%`;
    lblCrush.className = 'hw-mod-val' + (STATE.crushPct <= 55 ? ' critical' : STATE.crushPct < 85 ? ' stressed' : '');
    setSliderIfIdle(document.getElementById('slCrush'), STATE.crushPct);

    const lblFont = document.getElementById('lblFont');
    lblFont.textContent = `${STATE.fontScale.toFixed(2)}x`;
    lblFont.className = 'hw-mod-val' + (STATE.fontScale >= 1.65 ? ' critical' : STATE.fontScale > 1.2 ? ' stressed' : '');
    setSliderIfIdle(document.getElementById('slFont'), Math.round(STATE.fontScale * 100));

    const lblLocale = document.getElementById('lblLocale');
    lblLocale.textContent = STATE.locale;
    lblLocale.className = 'hw-mod-val' + (STATE.locale !== 'EN' ? ' stressed' : '');
    document.querySelectorAll('.locale-btn').forEach(b => {
      b.classList.toggle('active', b.dataset.locale === STATE.locale);
    });

    const lblDrain = document.getElementById('lblDrain');
    lblDrain.textContent = `${STATE.contrastDrain}%`;
    lblDrain.className = 'hw-mod-val' + (STATE.contrastDrain >= 45 ? ' critical' : STATE.contrastDrain > 15 ? ' stressed' : '');
    setSliderIfIdle(document.getElementById('slDrain'), STATE.contrastDrain);

    const btnRot = document.getElementById('btnRotateR3');
    if (btnRot) {
      btnRot.classList.toggle('active', STATE.r3Landscape);
      btnRot.setAttribute('aria-pressed', String(STATE.r3Landscape));
      document.getElementById('rotateR3Label').textContent = STATE.r3Landscape ? '⟲ LANDSCAPE' : '⟳ PORTRAIT';
    }

    document.getElementById('btnXray').classList.toggle('active', STATE.xray);
    document.getElementById('valHash').textContent = computeStateHash();
  }

  /* =========================================================================
     10. REAL GEOMETRIC + WCAG 2.1 VERIFIER & SVG OVERLAY RENDERER
     ========================================================================= */
  function runVerifier() {
    const t0 = performance.now();
    const ov = THEME_PALETTES[STATE.theme].overlay;
    const violations = [];
    let overlapCount = 0;
    let clipCount = 0;
    let contrastFailCount = 0;
    let minTargetPx = Infinity;
    let worstA11yRatio = Infinity;

    REALITY_IDS.forEach(rid => {
      const stage = document.querySelector(`[data-stage="${rid}"]`);
      const frame = document.getElementById(`frame-${rid}`);
      const svg = document.getElementById(`overlay-${rid}`);
      const pane = document.getElementById(`pane-${rid}`);
      const stageRect = stage.getBoundingClientRect();
      const frameRect = frame.getBoundingClientRect();

      if (stageRect.width === 0 || frameRect.width === 0) {
        return;
      }

      if (rid === 'r1') {
        document.getElementById('width-r1').textContent = `${Math.round(frameRect.width)}px`;
      } else if (rid === 'r3') {
        document.getElementById('width-r3').textContent = `${Math.round(frameRect.width)}×${Math.round(frameRect.height)}`;
      }

      const svgParts = [
        `<defs>
          <pattern id="hatch-${rid}" width="8" height="8" patternTransform="rotate(45 0 0)" patternUnits="userSpaceOnUse">
            <line x1="0" y1="0" x2="0" y2="8" stroke="${ov.fault}" stroke-width="1.4" stroke-opacity="0.82"/>
          </pattern>
        </defs>`
      ];

      let paneFaults = 0;

      // 1) Collect all geometric boxes inside this reality
      const boxes = Array.from(frame.querySelectorAll('[data-box]')).map(el => ({
        id: el.dataset.box,
        el,
        rect: el.getBoundingClientRect()
      }));

      // 2) Pairwise AABB Overlap Detection
      for (let i = 0; i < boxes.length; i++) {
        for (let j = i + 1; j < boxes.length; j++) {
          const a = boxes[i].rect;
          const b = boxes[j].rect;
          const ix1 = Math.max(a.left, b.left);
          const iy1 = Math.max(a.top, b.top);
          const ix2 = Math.min(a.right, b.right);
          const iy2 = Math.min(a.bottom, b.bottom);
          const iw = ix2 - ix1;
          const ih = iy2 - iy1;
          if (iw > 2 && ih > 2) {
            const area = Math.round(iw * ih);
            overlapCount++;
            paneFaults++;
            violations.push({
              type: 'OVERLAP',
              cls: 'v-overlap',
              rid,
              detail: `${boxes[i].id} ∩ ${boxes[j].id} (${area}px²)`
            });
            const rx = ix1 - stageRect.left;
            const ry = iy1 - stageRect.top;
            svgParts.push(
              `<rect x="${rx.toFixed(1)}" y="${ry.toFixed(1)}" width="${iw.toFixed(1)}" height="${ih.toFixed(1)}" fill="${ov.fault}" fill-opacity="0.14"/>`,
              `<rect x="${rx.toFixed(1)}" y="${ry.toFixed(1)}" width="${iw.toFixed(1)}" height="${ih.toFixed(1)}" fill="url(#hatch-${rid})" stroke="${ov.fault}" stroke-width="1.5"/>`
            );
            if (iw > 44 && ih > 13) {
              svgParts.push(
                `<rect x="${(rx + 2).toFixed(1)}" y="${(ry + 2).toFixed(1)}" width="${Math.min(iw - 4, 86).toFixed(1)}" height="12" rx="2" fill="${ov.badgeBg}" fill-opacity="0.92" stroke="${ov.fault}" stroke-width="0.7"/>`,
                `<text x="${(rx + 5).toFixed(1)}" y="${(ry + 10.5).toFixed(1)}" fill="${ov.fault}" font-family="JetBrains Mono, monospace" font-size="8.5" font-weight="700">${area}px²</text>`
              );
            }
          }
        }
      }

      // 3) Real Container & Text Clipping Detection (Horizontal + Vertical + RTL-aware)
      const clipSeen = new Set();
      const checkClipEl = (el, label) => {
        if (el.offsetParent === null) return;
        const r = el.getBoundingClientRect();
        if (r.width === 0 || r.height === 0) return;

        const outRight = r.right - frameRect.right;
        const outLeft = frameRect.left - r.left;
        const outBottom = r.bottom - frameRect.bottom;
        const outTop = frameRect.top - r.top;
        const maxOut = Math.max(outRight, outLeft, outBottom, outTop);
        const scrollDeltaX = el.scrollWidth - el.clientWidth;
        const scrollDeltaY = el.scrollHeight - el.clientHeight;

        if (maxOut > 2 || scrollDeltaX > 2 || scrollDeltaY > 2) {
          const key = `${rid}:${label}`;
          if (clipSeen.has(key)) return;
          clipSeen.add(key);

          const delta = Math.round(Math.max(maxOut, scrollDeltaX, scrollDeltaY));
          clipCount++;
          paneFaults++;
          violations.push({
            type: 'CLIP',
            cls: 'v-clip',
            rid,
            detail: `${label} overflows by +${delta}px`
          });

          const rx = Math.max(0, r.left - stageRect.left);
          const ry = Math.max(0, r.top - stageRect.top);
          const rw = Math.max(2, Math.min(stageRect.width - rx, r.width));
          const rh = Math.max(2, Math.min(stageRect.height - ry, r.height));

          let chevronPath;
          const isRtlScroll = STATE.locale === 'AR-RTL' && scrollDeltaX > 2 && outRight <= 2;
          if (outLeft > 2 || isRtlScroll) {
            chevronPath = `M ${(rx + 7).toFixed(1)} ${(ry + rh / 2 - 3).toFixed(1)} L ${(rx + 1).toFixed(1)} ${(ry + rh / 2).toFixed(1)} L ${(rx + 7).toFixed(1)} ${(ry + rh / 2 + 3).toFixed(1)}`;
          } else if ((outBottom > 2 || scrollDeltaY > 2) && outRight <= 2 && scrollDeltaX <= 2) {
            chevronPath = `M ${(rx + rw / 2 - 3).toFixed(1)} ${(ry + rh - 7).toFixed(1)} L ${(rx + rw / 2).toFixed(1)} ${(ry + rh - 1).toFixed(1)} L ${(rx + rw / 2 + 3).toFixed(1)} ${(ry + rh - 7).toFixed(1)}`;
          } else {
            chevronPath = `M ${(rx + rw - 7).toFixed(1)} ${(ry + rh / 2 - 3).toFixed(1)} L ${(rx + rw - 1).toFixed(1)} ${(ry + rh / 2).toFixed(1)} L ${(rx + rw - 7).toFixed(1)} ${(ry + rh / 2 + 3).toFixed(1)}`;
          }

          svgParts.push(
            `<rect x="${rx.toFixed(1)}" y="${ry.toFixed(1)}" width="${rw.toFixed(1)}" height="${rh.toFixed(1)}" fill="none" stroke="${ov.warn}" stroke-width="1.2" stroke-dasharray="3 2"/>`,
            `<path d="${chevronPath}" fill="none" stroke="${ov.fault}" stroke-width="1.5"/>`
          );
        }
      };

      boxes.forEach(b => checkClipEl(b.el, `box:${b.id}`));
      frame.querySelectorAll('[data-clip-check]').forEach((el, idx) => {
        const tag = el.dataset.clipLabel || el.dataset.i18n || el.dataset.bind || `el-${idx}`;
        checkClipEl(el, tag);
      });

      // 4) Real WCAG 2.1 Contrast Check (computed live from active theme CSS)
      let worstContrastEl = null;
      let worstContrastVal = Infinity;

      frame.querySelectorAll('[data-contrast-check]').forEach((el, idx) => {
        if (el.offsetParent === null) return;
        const fg = parseCssRgb(getComputedStyle(el).color);
        const bg = getEffectiveBackground(el);
        if (!fg || !bg) return;
        const ratio = wcagContrast(fg, bg);
        if (rid === 'r2' && ratio < worstA11yRatio) {
          worstA11yRatio = ratio;
        }
        if (ratio < 4.5) {
          contrastFailCount++;
          paneFaults++;
          if (ratio < worstContrastVal) {
            worstContrastVal = ratio;
            worstContrastEl = el;
          }
          const tag = el.dataset.clipLabel || el.dataset.i18n || el.dataset.bind || `txt-${idx}`;
          violations.push({
            type: 'CONTRAST',
            cls: 'v-contrast',
            rid,
            detail: `${tag} contrast ${ratio.toFixed(2)}:1 (< 4.5:1)`
          });
        }
      });

      if (worstContrastEl) {
        const r = worstContrastEl.getBoundingClientRect();
        const rx = Math.max(2, Math.min(stageRect.width - 78, r.left - stageRect.left));
        const ry = Math.max(2, r.top - stageRect.top - 13);
        svgParts.push(
          `<rect x="${rx.toFixed(1)}" y="${ry.toFixed(1)}" width="74" height="12" rx="2" fill="${ov.badgeBg}" stroke="${ov.fault}" stroke-width="1"/>`,
          `<text x="${(rx + 4).toFixed(1)}" y="${(ry + 9).toFixed(1)}" fill="${ov.fault}" font-family="JetBrains Mono, monospace" font-size="8" font-weight="700">WCAG ${worstContrastVal.toFixed(1)}:1</text>`
        );
      }

      // 5) Real Min Interactive Hit Target Size (buttons, tabs, knobs)
      frame.querySelectorAll('button, [role="tab"], [role="slider"]').forEach(ctrl => {
        if (ctrl.offsetParent === null) return;
        const r = ctrl.getBoundingClientRect();
        if (r.width === 0 || r.height === 0) return;
        const dim = Math.min(r.width, r.height);
        if (dim < minTargetPx) minTargetPx = dim;
      });

      // 6) X-Ray Wireframes & Spacing Vectors
      if (STATE.xray) {
        boxes.forEach(b => {
          const rx = b.rect.left - stageRect.left;
          const ry = b.rect.top - stageRect.top;
          const rw = b.rect.width;
          const rh = b.rect.height;
          svgParts.push(
            `<rect x="${rx.toFixed(1)}" y="${ry.toFixed(1)}" width="${rw.toFixed(1)}" height="${rh.toFixed(1)}" fill="${ov.accent}" fill-opacity="0.05" stroke="${ov.accent}" stroke-width="1" stroke-dasharray="3 2"/>`,
            `<rect x="${(rx + 1).toFixed(1)}" y="${(ry + 1).toFixed(1)}" width="64" height="11" fill="${ov.badgeBg}" fill-opacity="0.9"/>`,
            `<text x="${(rx + 3).toFixed(1)}" y="${(ry + 9).toFixed(1)}" fill="${ov.accent}" font-family="JetBrains Mono, monospace" font-size="7.5" font-weight="600">${Math.round(rw)}×${Math.round(rh)}px</text>`
          );
        });

        const chain = ['header', 'field', 'pads'];
        for (let k = 0; k < chain.length - 1; k++) {
          const a = boxes.find(b => b.id === chain[k]);
          const b = boxes.find(b => b.id === chain[k + 1]);
          if (a && b) {
            const gap = Math.round(b.rect.top - a.rect.bottom);
            if (gap > 0 && gap < 60) {
              const xMid = (b.rect.left + Math.min(b.rect.width * 0.5, 48) - stageRect.left);
              const y1 = a.rect.bottom - stageRect.top;
              const y2 = b.rect.top - stageRect.top;
              svgParts.push(
                `<line x1="${xMid.toFixed(1)}" y1="${y1.toFixed(1)}" x2="${xMid.toFixed(1)}" y2="${y2.toFixed(1)}" stroke="${ov.verify}" stroke-width="1.4"/>`,
                `<text x="${(xMid + 4).toFixed(1)}" y="${((y1 + y2) / 2 + 3).toFixed(1)}" fill="${ov.verify}" font-family="JetBrains Mono, monospace" font-size="7.5" font-weight="700">Δ${gap}px</text>`
              );
            }
          }
        }
      }

      svg.innerHTML = svgParts.join('');

      const badge = document.getElementById(`badge-${rid}`);
      badge.textContent = paneFaults === 0 ? '0 FAULTS' : `${paneFaults} FAULT${paneFaults === 1 ? '' : 'S'}`;
      badge.className = 'pane-tag ' + (paneFaults === 0 ? 'ok' : 'fault');
      pane.classList.toggle('has-fault', paneFaults > 0);

      const mobTab = document.querySelector(`[data-mobile-tab="${rid}"]`);
      if (mobTab) mobTab.classList.toggle('has-fault', paneFaults > 0);
    });

    const elapsedMs = performance.now() - t0;
    const totalFaults = overlapCount + clipCount + contrastFailCount;
    lastViolations = violations;
    lastTotalFaults = totalFaults;

    // Update Reality 02 live A11y contrast badge
    const a11yBadge = document.getElementById('a11y-ratio');
    if (isFinite(worstA11yRatio)) {
      const tier = worstA11yRatio >= 7 ? 'AAA' : worstA11yRatio >= 4.5 ? 'AA' : 'FAIL';
      a11yBadge.textContent = `${worstA11yRatio.toFixed(1)}:1 ${tier}`;
      a11yBadge.className = 'pane-tag ' + (tier === 'FAIL' ? 'fault' : tier === 'AA' ? 'warn' : 'ok');
    }

    // Update Top Telemetry Bar
    const pill = document.getElementById('statusPill');
    pill.classList.toggle('fault', totalFaults > 0);
    document.getElementById('statusText').textContent =
      totalFaults === 0 ? 'PASS // 0 FAULTS' : `FAULT // ${totalFaults} VIOLATION${totalFaults === 1 ? '' : 'S'}`;

    const setMetric = (cellId, valId, text, state) => {
      document.getElementById(valId).textContent = text;
      const cell = document.getElementById(cellId);
      cell.classList.remove('is-ok', 'is-warn', 'is-fault');
      if (state) cell.classList.add(state);
    };

    setMetric('mOverlaps', 'valOverlaps', String(overlapCount), overlapCount > 0 ? 'is-fault' : 'is-ok');
    setMetric('mClipped', 'valClipped', String(clipCount), clipCount > 0 ? 'is-warn' : 'is-ok');
    setMetric('mContrast', 'valContrast', String(contrastFailCount), contrastFailCount > 0 ? 'is-fault' : 'is-ok');

    const minT = isFinite(minTargetPx) ? Math.round(minTargetPx) : 24;
    setMetric('mTarget', 'valTarget', `${minT}px`, minT < 20 ? 'is-fault' : minT < 24 ? 'is-warn' : 'is-ok');
    document.getElementById('valSolve').textContent = `${elapsedMs.toFixed(2)} ms`;

    if (STATE.inspectorOpen) {
      renderInspector();
    }
  }

  function renderInspector() {
    const title = document.getElementById('inspectorTitle');
    const body = document.getElementById('inspectorBody');
    title.textContent = `VERIFIER LOG // ${lastTotalFaults} VIOLATION${lastTotalFaults === 1 ? '' : 'S'}`;

    if (lastViolations.length === 0) {
      body.innerHTML = `<div class="v-empty">0 VIOLATIONS // ALL 4 REALITIES PASS GEOMETRIC &amp; WCAG INVARIANTS</div>`;
      return;
    }

    const MAX_ROWS = 24;
    const shown = lastViolations.slice(0, MAX_ROWS);
    const remaining = lastViolations.length - shown.length;

    body.innerHTML = shown.map(v => `
      <div class="v-row ${v.cls}">
        <div>
          <strong style="color:var(--text)">${v.type}</strong>
          <span style="color:var(--muted)"> · ${REALITY_LABELS[v.rid]}</span>
          <div style="color:var(--muted);margin-top:2px;">${v.detail}</div>
        </div>
      </div>
    `).join('') + (remaining > 0 ? `<div class="v-more">+${remaining} more violation${remaining === 1 ? '' : 's'}</div>` : '');
  }

  function syncAndVerify() {
    renderAllRealities();
    runVerifier();
  }

  /* =========================================================================
     11. FINITE USER-DRIVEN OPTICAL LASER SWEEP (460ms, ZERO LOOPING)
     ========================================================================= */
  function fireVerifySweep(onComplete) {
    if (verifySweepRaf) {
      cancelAnimationFrame(verifySweepRaf);
      verifySweepRaf = null;
    }

    const items = REALITY_IDS.map(rid => ({
      pane: document.getElementById(`pane-${rid}`),
      el: document.getElementById(`scan-${rid}`),
      w: document.querySelector(`[data-stage="${rid}"]`).getBoundingClientRect().width
    }));

    const duration = 460;
    const start = performance.now();

    function step(now) {
      const t = Math.min(1, (now - start) / duration);
      const eased = 1 - Math.pow(1 - t, 3);
      items.forEach(item => {
        if (item.w <= 0) return;
        item.el.style.opacity = t < 0.92 ? '1' : String(Math.max(0, (1 - t) * 12.5));
        const x = -52 + eased * (item.w + 60);
        item.el.style.transform = `translateX(${x.toFixed(1)}px)`;
        item.pane.classList.toggle('scan-pulse', t >= 0.78 && t < 1);
      });
      if (t < 1) {
        verifySweepRaf = requestAnimationFrame(step);
      } else {
        items.forEach(item => {
          item.el.style.opacity = '0';
          item.el.style.transform = 'translateX(-52px)';
          item.pane.classList.remove('scan-pulse');
        });
        verifySweepRaf = null;
        if (typeof onComplete === 'function') onComplete();
        renderAllCanvases();
        runVerifier();
      }
    }

    runVerifier();
    verifySweepRaf = requestAnimationFrame(step);
  }

  /* =========================================================================
     12. CORRUPT GEOMETRY, AUTO-HEAL & RESET DETERMINISTIC SOLVERS
     ========================================================================= */
  function cancelActiveDrag() {
    if (dragVerifyRaf) {
      cancelAnimationFrame(dragVerifyRaf);
      dragVerifyRaf = null;
    }
    if (dragState) {
      dragState.card.classList.remove('dragging');
      dragState = null;
    }
  }

  function setHealingFrames(enabled) {
    REALITY_IDS.forEach(rid => {
      document.getElementById(`frame-${rid}`).classList.toggle('is-healing', enabled);
    });
  }

  function corruptGeometry() {
    cancelActiveDrag();
    STATE.corruptionStep += 1;
    const rng = mulberry32(0xB0417000 + STATE.corruptionStep * 7919);
    STATE.offsets.header = {
      x: Math.round((rng() - 0.5) * 44),
      y: Math.round(14 + rng() * 24)
    };
    STATE.offsets.field = {
      x: Math.round(16 + rng() * 32),
      y: Math.round((rng() - 0.5) * 28)
    };
    STATE.offsets.knobs = {
      x: Math.round(-(16 + rng() * 32)),
      y: Math.round((rng() - 0.5) * 28)
    };
    STATE.offsets.pads = {
      x: Math.round((rng() - 0.5) * 44),
      y: Math.round(-(16 + rng() * 26))
    };
    syncAndVerify();
  }

  function autoHeal() {
    cancelActiveDrag();
    setHealingFrames(true);

    Object.keys(STATE.offsets).forEach(k => {
      STATE.offsets[k] = { x: 0, y: 0 };
    });
    STATE.crushPct = 100;
    STATE.fontScale = 1.0;
    STATE.contrastDrain = 0;
    STATE.locale = 'EN';
    STATE.corruptionStep = 0;

    syncAndVerify();
    // 460ms sweep finishes strictly after 140ms width & 240ms card transform transitions
    fireVerifySweep(() => {
      setHealingFrames(false);
    });
  }

  function resetAll(closeInspector = false) {
    cancelActiveDrag();
    AudioEngine.muteAll();
    setHealingFrames(false);
    const keepTheme = STATE.theme;
    const keepInspector = closeInspector ? false : STATE.inspectorOpen;
    const keepMobileTab = STATE.mobileTab;
    STATE = createInitialState(keepTheme);
    STATE.inspectorOpen = keepInspector;
    STATE.mobileTab = keepMobileTab;
    if (closeInspector) {
      document.getElementById('inspectorDrawer').classList.remove('open');
      document.getElementById('btnInspect').classList.remove('active');
    }
    syncAndVerify();
  }

  /* =========================================================================
     13. SYNCHRONIZED POINTER MIRROR (GHOST CURSOR + CONTROL HIGHLIGHT)
     ========================================================================= */
  let activeHoverCtrl = null;

  function clearMirrorHover() {
    if (!activeHoverCtrl) return;
    document.querySelectorAll('.mirror-hover').forEach(el => el.classList.remove('mirror-hover'));
    activeHoverCtrl = null;
  }

  function hideAllGhostCursors() {
    REALITY_IDS.forEach(rid => {
      document.getElementById(`cursor-${rid}`).classList.remove('visible');
    });
    clearMirrorHover();
  }

  function bindPointerMirror() {
    REALITY_IDS.forEach(sourceRid => {
      const stage = document.querySelector(`[data-stage="${sourceRid}"]`);
      const sourceFrame = document.getElementById(`frame-${sourceRid}`);

      stage.addEventListener('pointermove', e => {
        if (e.pointerType === 'touch') return;
        const srcRect = sourceFrame.getBoundingClientRect();
        if (srcRect.width === 0 || srcRect.height === 0) return;

        const nx = Math.max(0, Math.min(1, (e.clientX - srcRect.left) / srcRect.width));
        const ny = Math.max(0, Math.min(1, (e.clientY - srcRect.top) / srcRect.height));

        const hoveredCtrl = e.target.closest('[data-ctrl]');
        const ctrlId = hoveredCtrl ? hoveredCtrl.dataset.ctrl : null;

        if (ctrlId !== activeHoverCtrl) {
          clearMirrorHover();
          if (ctrlId) {
            activeHoverCtrl = ctrlId;
            document.querySelectorAll(`[data-ctrl="${ctrlId}"]`).forEach(el => el.classList.add('mirror-hover'));
          }
        }

        REALITY_IDS.forEach(targetRid => {
          const cursorEl = document.getElementById(`cursor-${targetRid}`);
          if (targetRid === sourceRid) {
            cursorEl.classList.remove('visible');
            return;
          }
          const targetStage = document.querySelector(`[data-stage="${targetRid}"]`);
          const targetFrame = document.getElementById(`frame-${targetRid}`);
          const tStageRect = targetStage.getBoundingClientRect();
          const tFrameRect = targetFrame.getBoundingClientRect();
          if (tStageRect.width === 0 || tFrameRect.width === 0) {
            cursorEl.classList.remove('visible');
            return;
          }

          let gx, gy;
          if (ctrlId) {
            const match = targetFrame.querySelector(`[data-ctrl="${ctrlId}"]`);
            if (match && match.offsetParent !== null) {
              const mr = match.getBoundingClientRect();
              gx = (mr.left + mr.width / 2) - tStageRect.left;
              gy = (mr.top + mr.height / 2) - tStageRect.top;
            } else {
              gx = (tFrameRect.left - tStageRect.left) + nx * tFrameRect.width;
              gy = (tFrameRect.top - tStageRect.top) + ny * tFrameRect.height;
            }
          } else {
            gx = (tFrameRect.left - tStageRect.left) + nx * tFrameRect.width;
            gy = (tFrameRect.top - tStageRect.top) + ny * tFrameRect.height;
          }

          cursorEl.style.transform = `translate3d(${gx.toFixed(1)}px, ${gy.toFixed(1)}px, 0)`;
          cursorEl.classList.add('visible');
        });
      });

      stage.addEventListener('pointerleave', hideAllGhostCursors);
    });
  }

  /* =========================================================================
     14. DIRECT CARD DRAGGING IN REALITY 04 (ISOLATED FROM SYNTH CONTROLS)
     ========================================================================= */
  function bindChaosDragging() {
    const r4Frame = document.getElementById('frame-r4');

    r4Frame.addEventListener('pointerdown', e => {
      if (e.target.closest('canvas, button, input, [data-knob], [data-pad], [role="slider"], [role="switch"], [role="tab"]')) return;
      const card = e.target.closest('[data-card-id]');
      if (!card) return;

      const id = card.dataset.cardId;
      const startOff = STATE.offsets[id] || { x: 0, y: 0 };
      dragState = {
        card,
        id,
        startX: e.clientX,
        startY: e.clientY,
        origX: startOff.x,
        origY: startOff.y,
        pointerId: e.pointerId
      };
      card.classList.add('dragging');
      if (card.setPointerCapture) {
        try { card.setPointerCapture(e.pointerId); } catch (_) {}
      }
      e.preventDefault();
    });

    r4Frame.addEventListener('pointermove', e => {
      if (!dragState || e.pointerId !== dragState.pointerId) return;
      const dx = Math.round(dragState.origX + (e.clientX - dragState.startX));
      const dy = Math.round(dragState.origY + (e.clientY - dragState.startY));
      STATE.offsets[dragState.id] = { x: dx, y: dy };
      dragState.card.style.transform = `translate(${dx}px, ${dy}px)`;
      document.getElementById('valHash').textContent = computeStateHash();
      if (!dragVerifyRaf) {
        dragVerifyRaf = requestAnimationFrame(() => {
          dragVerifyRaf = null;
          runVerifier();
        });
      }
    });

    const endDrag = e => {
      if (!dragState) return;
      if (e && e.pointerId !== undefined && e.pointerId !== dragState.pointerId) return;
      cancelActiveDrag();
      runVerifier();
    };

    r4Frame.addEventListener('pointerup', endDrag);
    r4Frame.addEventListener('pointercancel', endDrag);
    r4Frame.addEventListener('lostpointercapture', endDrag);
  }

  /* =========================================================================
     15. SYNTH-04 TACTILE INTERACTIONS (PUCKS, ROTARY KNOBS, 8-PAD PAINTING)
     ========================================================================= */
  function bindSynthInteractions() {
    const quad = document.getElementById('quadGrid');

    // A) 2D Vector Field Puck Dragging (across ALL 4 realities)
    REALITY_IDS.forEach(rid => {
      const canvas = document.querySelector(`[data-field-canvas="${rid}"]`);

      const clampNorm = v => Math.max(0.07, Math.min(0.93, v));

      const updatePuckFromEvent = (e, puckId) => {
        const rect = canvas.getBoundingClientRect();
        if (rect.width <= 0 || rect.height <= 0) return;
        const nx = clampNorm((e.clientX - rect.left) / rect.width);
        const ny = clampNorm((e.clientY - rect.top) / rect.height);
        STATE.pucks[puckId] = { x: nx, y: ny };
        renderAllRealities();
        AudioEngine.updateContinuousVoice();
      };

      canvas.addEventListener('pointerdown', e => {
        const rect = canvas.getBoundingClientRect();
        if (rect.width <= 0 || rect.height <= 0) return;
        const px = e.clientX - rect.left;
        const py = e.clientY - rect.top;

        // Pick nearest attractor puck
        let bestId = 'A';
        let bestDist = Infinity;
        ['A', 'B', 'F'].forEach(id => {
          const d = Math.hypot(STATE.pucks[id].x * rect.width - px, STATE.pucks[id].y * rect.height - py);
          if (d < bestDist) {
            bestDist = d;
            bestId = id;
          }
        });

        activePuckDrag = { canvas, puckId: bestId, pointerId: e.pointerId };
        canvas.classList.add('dragging-puck');
        if (canvas.setPointerCapture) {
          try { canvas.setPointerCapture(e.pointerId); } catch (_) {}
        }
        AudioEngine.startContinuousVoice();
        updatePuckFromEvent(e, bestId);
        e.preventDefault();
        e.stopPropagation();
      });

      canvas.addEventListener('pointermove', e => {
        if (!activePuckDrag || activePuckDrag.canvas !== canvas || e.pointerId !== activePuckDrag.pointerId) return;
        updatePuckFromEvent(e, activePuckDrag.puckId);
      });

      const endPuckDrag = e => {
        if (!activePuckDrag || activePuckDrag.canvas !== canvas) return;
        if (e && e.pointerId !== undefined && e.pointerId !== activePuckDrag.pointerId) return;
        canvas.classList.remove('dragging-puck');
        activePuckDrag = null;
        AudioEngine.stopContinuousVoice();
        renderAllCanvases();
        runVerifier();
      };

      canvas.addEventListener('pointerup', endPuckDrag);
      canvas.addEventListener('pointercancel', endPuckDrag);
      canvas.addEventListener('lostpointercapture', endPuckDrag);
    });

    // B) Machined Rotary Encoders (Vertical Pointer Drag + Wheel + Keyboard)
    quad.querySelectorAll('[data-knob]').forEach(knobEl => {
      const key = knobEl.dataset.knob;

      knobEl.addEventListener('pointerdown', e => {
        activeKnobDrag = {
          el: knobEl,
          key,
          startY: e.clientY,
          origVal: STATE.knobs[key],
          pointerId: e.pointerId
        };
        knobEl.classList.add('active-drag');
        if (knobEl.setPointerCapture) {
          try { knobEl.setPointerCapture(e.pointerId); } catch (_) {}
        }
        AudioEngine.startContinuousVoice();
        e.preventDefault();
        e.stopPropagation();
      });

      knobEl.addEventListener('pointermove', e => {
        if (!activeKnobDrag || activeKnobDrag.el !== knobEl || e.pointerId !== activeKnobDrag.pointerId) return;
        const delta = (activeKnobDrag.startY - e.clientY) * 0.72;
        const next = Math.max(0, Math.min(100, Math.round(activeKnobDrag.origVal + delta)));
        if (next !== STATE.knobs[key]) {
          STATE.knobs[key] = next;
          renderAllRealities();
          AudioEngine.updateContinuousVoice();
        }
      });

      const endKnobDrag = e => {
        if (!activeKnobDrag || activeKnobDrag.el !== knobEl) return;
        if (e && e.pointerId !== undefined && e.pointerId !== activeKnobDrag.pointerId) return;
        knobEl.classList.remove('active-drag');
        activeKnobDrag = null;
        AudioEngine.stopContinuousVoice();
        runVerifier();
      };

      knobEl.addEventListener('pointerup', endKnobDrag);
      knobEl.addEventListener('pointercancel', endKnobDrag);
      knobEl.addEventListener('lostpointercapture', endKnobDrag);

      knobEl.addEventListener('wheel', e => {
        e.preventDefault();
        const step = e.deltaY < 0 ? 3 : -3;
        const next = Math.max(0, Math.min(100, STATE.knobs[key] + step));
        if (next !== STATE.knobs[key]) {
          STATE.knobs[key] = next;
          syncAndVerify();
          if (STATE.audioEnabled) AudioEngine.playPluck(220 + next * 4, true);
        }
      }, { passive: false });

      knobEl.addEventListener('dblclick', e => {
        e.stopPropagation();
        STATE.knobs[key] = KNOB_DEFAULTS[key];
        syncAndVerify();
      });

      knobEl.addEventListener('keydown', e => {
        let delta = 0;
        if (e.key === 'ArrowUp' || e.key === 'ArrowRight') delta = 2;
        else if (e.key === 'ArrowDown' || e.key === 'ArrowLeft') delta = -2;
        else if (e.key === 'PageUp') delta = 10;
        else if (e.key === 'PageDown') delta = -10;
        else if (e.key === 'Home') delta = -100;
        else if (e.key === 'End') delta = 100;
        else return;

        e.preventDefault();
        const next = Math.max(0, Math.min(100, STATE.knobs[key] + delta));
        if (next !== STATE.knobs[key]) {
          STATE.knobs[key] = next;
          syncAndVerify();
          if (STATE.audioEnabled) AudioEngine.playPluck(220 + next * 4, true);
        }
      });
    });

    // C) 8-Pad Tactile Matrix: Click + Click-Drag Painting
    quad.addEventListener('pointerdown', e => {
      const pad = e.target.closest('[data-pad]');
      if (!pad) return;
      const idx = Number(pad.dataset.pad);
      const nextVal = !STATE.pads[idx];
      STATE.pads[idx] = nextVal;
      activePadPaint = { pointerId: e.pointerId, targetVal: nextVal, lastIdx: idx };
      syncAndVerify();
      AudioEngine.playPluck(PAD_NOTES_BASE[idx].freq, nextVal);
      e.preventDefault();
      e.stopPropagation();
    });

    window.addEventListener('pointermove', e => {
      if (!activePadPaint || e.pointerId !== activePadPaint.pointerId) return;
      const hit = document.elementFromPoint(e.clientX, e.clientY);
      const pad = hit ? hit.closest('[data-pad]') : null;
      if (!pad) return;
      const idx = Number(pad.dataset.pad);
      if (idx !== activePadPaint.lastIdx) {
        activePadPaint.lastIdx = idx;
        if (STATE.pads[idx] !== activePadPaint.targetVal) {
          STATE.pads[idx] = activePadPaint.targetVal;
          syncAndVerify();
          AudioEngine.playPluck(PAD_NOTES_BASE[idx].freq, activePadPaint.targetVal);
        }
      }
    });

    const endPadPaint = e => {
      if (!activePadPaint) return;
      if (e && e.pointerId !== undefined && e.pointerId !== activePadPaint.pointerId) return;
      activePadPaint = null;
    };

    window.addEventListener('pointerup', endPadPaint);
    window.addEventListener('pointercancel', endPadPaint);
  }

  /* =========================================================================
     16. SHARED APP EVENT DELEGATION & HARDWARE TOOLBAR BINDINGS
     ========================================================================= */
  function toggleTheme() {
    STATE.theme = STATE.theme === 'tungsten' ? 'alabaster' : 'tungsten';
    syncAndVerify();
  }

  function toggleR3Orientation() {
    setHealingFrames(false);
    STATE.r3Landscape = !STATE.r3Landscape;
    syncAndVerify();
  }

  function bindInteractions() {
    const quad = document.getElementById('quadGrid');

    quad.addEventListener('click', e => {
      const btn = e.target.closest('[data-action]');
      if (!btn) return;
      const act = btn.dataset.action;
      const val = btn.dataset.val;

      if (act === 'wave') {
        STATE.wave = val;
        syncAndVerify();
        if (STATE.audioEnabled) AudioEngine.playPluck(330, true);
      } else if (act === 'audio') {
        STATE.audioEnabled = !STATE.audioEnabled;
        if (STATE.audioEnabled) {
          AudioEngine.ensureContext();
          AudioEngine.playPluck(440, true);
        } else {
          AudioEngine.muteAll();
        }
        syncAndVerify();
      }
    });

    document.querySelectorAll('[data-mobile-tab]').forEach(tab => {
      tab.addEventListener('click', () => {
        STATE.mobileTab = tab.dataset.mobileTab;
        syncAndVerify();
      });
    });

    document.getElementById('slCrush').addEventListener('input', e => {
      setHealingFrames(false);
      STATE.crushPct = Number(e.target.value);
      syncAndVerify();
    });

    document.getElementById('slFont').addEventListener('input', e => {
      STATE.fontScale = Number(e.target.value) / 100;
      syncAndVerify();
    });

    document.getElementById('slDrain').addEventListener('input', e => {
      STATE.contrastDrain = Number(e.target.value);
      syncAndVerify();
    });

    document.querySelectorAll('.locale-btn').forEach(btn => {
      btn.addEventListener('click', () => {
        STATE.locale = btn.dataset.locale;
        syncAndVerify();
      });
    });

    document.getElementById('btnCorrupt').addEventListener('click', corruptGeometry);
    document.getElementById('btnVerify').addEventListener('click', () => fireVerifySweep());
    document.getElementById('btnHeal').addEventListener('click', autoHeal);

    document.getElementById('btnTheme').addEventListener('click', e => {
      const opt = e.target.closest('[data-theme-opt]');
      if (opt && opt.dataset.themeOpt !== STATE.theme) {
        STATE.theme = opt.dataset.themeOpt;
        syncAndVerify();
      } else {
        toggleTheme();
      }
    });

    document.getElementById('btnXray').addEventListener('click', () => {
      STATE.xray = !STATE.xray;
      syncAndVerify();
    });

    const toggleInspector = () => {
      STATE.inspectorOpen = !STATE.inspectorOpen;
      document.getElementById('inspectorDrawer').classList.toggle('open', STATE.inspectorOpen);
      document.getElementById('btnInspect').classList.toggle('active', STATE.inspectorOpen);
      if (STATE.inspectorOpen) renderInspector();
    };

    document.getElementById('btnInspect').addEventListener('click', toggleInspector);
    document.getElementById('statusPill').addEventListener('click', toggleInspector);
    document.getElementById('mOverlaps').addEventListener('click', toggleInspector);
    document.getElementById('mClipped').addEventListener('click', toggleInspector);
    document.getElementById('mContrast').addEventListener('click', toggleInspector);
    document.getElementById('btnCloseInspector').addEventListener('click', toggleInspector);

    document.getElementById('btnReset').addEventListener('click', () => resetAll(false));
    document.getElementById('btnRotateR3').addEventListener('click', toggleR3Orientation);

    window.addEventListener('keydown', e => {
      if (e.metaKey || e.ctrlKey || e.altKey) return;

      const targetEl = e.target && typeof e.target.closest === 'function' ? e.target : null;

      if (e.code === 'Space') {
        if (targetEl && targetEl.closest('button, input, textarea, select, a, [role="button"], [role="switch"], [role="tab"], [role="slider"]')) return;
        e.preventDefault();
        fireVerifySweep();
        return;
      }

      if (targetEl && targetEl.closest('input, textarea, select, [contenteditable="true"]')) return;

      if (e.key === 'x' || e.key === 'X') {
        STATE.xray = !STATE.xray;
        syncAndVerify();
      } else if (e.key === 't' || e.key === 'T') {
        toggleTheme();
      } else if (e.key === 'c' || e.key === 'C') {
        corruptGeometry();
      } else if (e.key === 'h' || e.key === 'H') {
        autoHeal();
      } else if (e.key === 'o' || e.key === 'O') {
        toggleR3Orientation();
      } else if (e.key === 'r' || e.key === 'R') {
        resetAll(true);
      } else if (e.key === 'Escape' && STATE.inspectorOpen) {
        toggleInspector();
      }
    });

    const scheduleResizeRefresh = () => {
      if (!resizeRaf) {
        resizeRaf = requestAnimationFrame(() => {
          resizeRaf = null;
          renderAllCanvases();
          runVerifier();
        });
      }
    };

    window.addEventListener('resize', scheduleResizeRefresh);

    if (typeof ResizeObserver === 'function') {
      const ro = new ResizeObserver(scheduleResizeRefresh);
      const r3Frame = document.getElementById('frame-r3');
      if (r3Frame) ro.observe(r3Frame);
    }

    if (document.fonts && document.fonts.ready) {
      document.fonts.ready.then(() => {
        renderAllCanvases();
        runVerifier();
      });
    }
  }

  /* =========================================================================
     17. BOOTSTRAP
     ========================================================================= */
  initRealities();
  bindInteractions();
  bindSynthInteractions();
  bindPointerMirror();
  bindChaosDragging();
  syncAndVerify();
})();
