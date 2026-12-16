/*
 * Ruby-in-the-browser stdlib for lyn-rails (.lynr).
 * Parsed by runtime/build.mjs into runtime/dist/rb.json so pages ship ONLY the Ruby helpers they actually use.
 */
(({ php, global }) => {
  function isHash(v) {
    return v !== null && typeof v === 'object' && !Array.isArray(v);
  }
  function toStr(v) {
    return v === null || v === undefined ? '' : String(v);
  }
  function isTruthy(v) {
    return v !== false && v !== null && v !== undefined;
  }

  // A Ruby hash is a JS object whose own keys are its keys. Anything else an object answers to (__proto__,
  // constructor, toString) is JavaScript's: reading it as a key and writing into what came back would change
  // every object on the page (prototype pollution: h[k1][k2] = v with k1 = "__proto__" from data).
  function hasOwn(o, k) {
    return Object.prototype.hasOwnProperty.call(o, k);
  }
  function lynPermissions() {
    if (Array.isArray(global.__lyn_permissions)) return global.__lyn_permissions;
    if (global.document && typeof global.document.querySelector === 'function') {
      const m = global.document.querySelector('meta[name="lyn-permissions"]');
      if (m) {
        try {
          const parsed = JSON.parse(m.getAttribute('content') || '[]');
          if (Array.isArray(parsed)) return parsed;
        } catch (_) {}
      }
    }
    return [];
  }

  const rb = {
    // h[k] in browser code: own keys only (a string's characters and an array's elements are its own too)
    at(o, k) {
      if (o === null || o === undefined) return null;
      if (typeof o === 'string') {
        const i = Number(k);
        const c = o.charAt(i < 0 ? o.length + i : i);
        return Number.isInteger(i) && c !== '' ? c : null;
      }
      if (typeof o !== 'object') return null;
      if (Array.isArray(o) && typeof k === 'number' && k < 0) k = o.length + k;
      const v = hasOwn(o, k) && !(k === 'length' && Array.isArray(o)) ? o[k] : undefined;
      return v === undefined ? null : v;
    },
    // h[k] = v in browser code: '__proto__' is a key like any other, as JSON.parse makes it
    aset(o, k, v) {
      if (o === null || typeof o !== 'object') throw new TypeError("undefined method '[]=' for " + (o === null ? 'nil' : typeof o));
      if (k === '__proto__') Object.defineProperty(o, k, { value: v, writable: true, enumerable: true, configurable: true });
      else o[k] = v;
      return v;
    },
    truthy(v) {
      return v !== false && v !== null && v !== undefined;
    },
    str(v) {
      return v === null || v === undefined ? '' : String(v);
    },
    upcase(s) {
      return toStr(s).toUpperCase();
    },
    downcase(s) {
      return toStr(s).toLowerCase();
    },
    capitalize(s) {
      const t = toStr(s);
      return t.length === 0 ? '' : t[0].toUpperCase() + t.slice(1).toLowerCase();
    },
    strip(s) {
      return toStr(s).trim();
    },
    lstrip(s) {
      return toStr(s).trimStart();
    },
    rstrip(s) {
      return toStr(s).trimEnd();
    },
    chomp(s, sep) {
      const t = toStr(s);
      if (sep === undefined) return t.replace(/(?:\r\n|\r|\n)$/, '');
      return sep !== '' && t.endsWith(sep) ? t.slice(0, -sep.length) : t;
    },
    length(v) {
      if (v === null || v === undefined) return 0;
      if (typeof v === 'string' || Array.isArray(v)) return v.length;
      if (isHash(v)) return Object.keys(v).length;
      return 0;
    },
    empty(v) {
      return rb.length(v) === 0;
    },
    blank(v) {
      if (v === null || v === undefined || v === false) return true;
      if (typeof v === 'string') return v.trim() === '';
      if (Array.isArray(v)) return v.length === 0;
      if (isHash(v)) return Object.keys(v).length === 0;
      return false;
    },
    present(v) {
      return !rb.blank(v);
    },
    nil(v) {
      return v === null || v === undefined;
    },
    include(target, item) {
      if (typeof target === 'string') return target.includes(toStr(item));
      if (Array.isArray(target)) return target.includes(item);
      if (isHash(target)) return Object.prototype.hasOwnProperty.call(target, String(item));
      return false;
    },
    start_with(s, ...prefixes) {
      const t = toStr(s);
      return prefixes.some((p) => t.startsWith(toStr(p)));
    },
    end_with(s, ...suffixes) {
      const t = toStr(s);
      return suffixes.some((p) => t.endsWith(toStr(p)));
    },
    split(s, sep, limit) {
      const t = toStr(s);
      if (sep === undefined || sep === null) {
        const trimmed = t.trim();
        return trimmed === '' ? [] : trimmed.split(/\s+/);
      }
      return limit === undefined ? t.split(sep) : t.split(sep, limit);
    },
    join(arr, sep) {
      return Array.isArray(arr) ? arr.map((x) => (x == null ? '' : String(x))).join(sep === undefined ? '' : String(sep)) : '';
    },
    gsub(s, pattern, repl) {
      const t = toStr(s);
      if (pattern instanceof RegExp) {
        const flags = pattern.flags.includes('g') ? pattern.flags : pattern.flags + 'g';
        return t.replace(new RegExp(pattern.source, flags), repl);
      }
      return t.split(toStr(pattern)).join(toStr(repl));
    },
    sub(s, pattern, repl) {
      return toStr(s).replace(pattern instanceof RegExp ? pattern : toStr(pattern), repl);
    },
    chars(s) {
      return Array.from(toStr(s));
    },
    lines(s) {
      const t = toStr(s);
      return t === '' ? [] : t.split(/(?<=\n)/);
    },
    reverse(v) {
      if (typeof v === 'string') return Array.from(v).reverse().join('');
      if (Array.isArray(v)) return v.slice().reverse();
      return v;
    },
    slice(v, start, len) {
      if (typeof v === 'string' || Array.isArray(v)) {
        const n = v.length;
        const i = start < 0 ? Math.max(0, n + start) : start;
        if (len === undefined) return v[i] === undefined ? null : v[i];
        return v.slice(i, i + len);
      }
      return null;
    },
    index(v, needle) {
      if (typeof v === 'string' || Array.isArray(v)) {
        const idx = v.indexOf(needle);
        return idx === -1 ? null : idx;
      }
      return null;
    },
    to_i(v) {
      const n = parseInt(v, 10);
      return Number.isNaN(n) ? 0 : n;
    },
    to_f(v) {
      const n = parseFloat(v);
      return Number.isNaN(n) ? 0.0 : n;
    },
    to_s(v) {
      return toStr(v);
    },
    abs(n) {
      return Math.abs(Number(n) || 0);
    },
    round(n, digits) {
      const v = Number(n) || 0;
      if (!digits) return Math.round(v);
      const p = Math.pow(10, digits);
      return Math.round(v * p) / p;
    },
    floor(n) {
      return Math.floor(Number(n) || 0);
    },
    ceil(n) {
      return Math.ceil(Number(n) || 0);
    },
    clamp(n, lo, hi) {
      const v = Number(n) || 0;
      if (lo !== null && lo !== undefined && v < lo) return lo;
      if (hi !== null && hi !== undefined && v > hi) return hi;
      return v;
    },
    between(n, lo, hi) {
      return n >= lo && n <= hi;
    },
    even(n) {
      return (Number(n) | 0) % 2 === 0;
    },
    odd(n) {
      return Math.abs(Number(n) | 0) % 2 === 1;
    },
    zero(n) {
      return Number(n) === 0;
    },
    positive(n) {
      return Number(n) > 0;
    },
    negative(n) {
      return Number(n) < 0;
    },
    map(col, fn) {
      if (Array.isArray(col)) return col.map((v, i) => fn(v, i));
      if (isHash(col)) return Object.entries(col).map(([k, v]) => fn(k, v));
      return [];
    },
    each_with_index(col, fn) {
      if (Array.isArray(col)) return col.map((v, i) => fn(v, i));
      return [];
    },
    select(col, fn) {
      if (Array.isArray(col)) return col.filter((v, i) => isTruthy(fn(v, i)));
      if (isHash(col)) {
        const out = {};
        for (const [k, v] of Object.entries(col)) {
          if (isTruthy(fn(k, v))) out[k] = v;
        }
        return out;
      }
      return [];
    },
    reject(col, fn) {
      if (Array.isArray(col)) return col.filter((v, i) => !isTruthy(fn(v, i)));
      if (isHash(col)) {
        const out = {};
        for (const [k, v] of Object.entries(col)) {
          if (!isTruthy(fn(k, v))) out[k] = v;
        }
        return out;
      }
      return [];
    },
    find(col, fn) {
      if (!Array.isArray(col)) return null;
      const hit = col.find((v, i) => isTruthy(fn(v, i)));
      return hit === undefined ? null : hit;
    },
    any(col, fn) {
      if (!Array.isArray(col)) return false;
      return fn ? col.some((v, i) => isTruthy(fn(v, i))) : col.some(isTruthy);
    },
    all(col, fn) {
      if (!Array.isArray(col)) return true;
      return fn ? col.every((v, i) => isTruthy(fn(v, i))) : col.every(isTruthy);
    },
    none(col, fn) {
      return !rb.any(col, fn);
    },
    count(col, fn) {
      if (typeof col === 'string') return col.length;
      if (isHash(col)) return Object.keys(col).length;
      if (!Array.isArray(col)) return 0;
      if (typeof fn === 'function') return col.filter((v, i) => isTruthy(fn(v, i))).length;
      if (fn !== undefined) return col.filter((v) => v === fn).length;
      return col.length;
    },
    sum(col, fn) {
      if (!Array.isArray(col)) return 0;
      let acc = 0;
      for (let i = 0; i < col.length; i++) acc += Number(fn ? fn(col[i], i) : col[i]) || 0;
      return acc;
    },
    min(col) {
      if (!Array.isArray(col) || col.length === 0) return null;
      return col.reduce((a, b) => (b < a ? b : a));
    },
    max(col) {
      if (!Array.isArray(col) || col.length === 0) return null;
      return col.reduce((a, b) => (b > a ? b : a));
    },
    uniq(col, fn) {
      if (!Array.isArray(col)) return [];
      const seen = new Set();
      const out = [];
      for (let i = 0; i < col.length; i++) {
        const key = fn ? fn(col[i], i) : col[i];
        if (!seen.has(key)) {
          seen.add(key);
          out.push(col[i]);
        }
      }
      return out;
    },
    compact(col) {
      if (Array.isArray(col)) return col.filter((v) => v !== null && v !== undefined);
      if (isHash(col)) {
        const out = {};
        for (const [k, v] of Object.entries(col)) {
          if (v !== null && v !== undefined) out[k] = v;
        }
        return out;
      }
      return col;
    },
    flatten(col, depth) {
      return Array.isArray(col) ? col.flat(depth === undefined ? Infinity : depth) : [];
    },
    sort(col) {
      if (!Array.isArray(col)) return [];
      return col.slice().sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    },
    sort_by(col, fn) {
      if (!Array.isArray(col)) return [];
      return col.slice().sort((a, b) => {
        const ka = fn(a);
        const kb = fn(b);
        return ka < kb ? -1 : ka > kb ? 1 : 0;
      });
    },
    group_by(col, fn) {
      const out = {};
      if (!Array.isArray(col)) return out;
      for (let i = 0; i < col.length; i++) {
        const k = String(fn(col[i], i));
        (out[k] || (out[k] = [])).push(col[i]);
      }
      return out;
    },
    first(col, n) {
      if (!Array.isArray(col)) return null;
      if (n !== undefined) return col.slice(0, n);
      return col.length > 0 ? col[0] : null;
    },
    last(col, n) {
      if (!Array.isArray(col)) return null;
      if (n !== undefined) return col.slice(-n);
      return col.length > 0 ? col[col.length - 1] : null;
    },
    take(col, n) {
      return Array.isArray(col) ? col.slice(0, n) : [];
    },
    drop(col, n) {
      return Array.isArray(col) ? col.slice(n) : [];
    },
    concat(a, b) {
      return (Array.isArray(a) ? a : []).concat(Array.isArray(b) ? b : []);
    },
    keys(h) {
      return isHash(h) ? Object.keys(h) : [];
    },
    values(h) {
      return isHash(h) ? Object.values(h) : [];
    },
    merge(a, b) {
      // spread defines own keys: Object.assign would set a '__proto__' key as the result's prototype
      return { ...(isHash(a) ? a : {}), ...(isHash(b) ? b : {}) };
    },
    fetch(h, key, fallback) {
      if (isHash(h) && Object.prototype.hasOwnProperty.call(h, String(key))) return h[String(key)];
      return fallback === undefined ? null : fallback;
    },
    dig(obj, ...keys) {
      let cur = obj;
      for (const k of keys) {
        if (cur === null || cur === undefined) return null;
        cur = rb.at(cur, k);
      }
      return cur === undefined ? null : cur;
    },
    range(a, b, exclusive) {
      const out = [];
      const end = exclusive ? b - 1 : b;
      for (let i = a; i <= end; i++) out.push(i);
      return out;
    },
    format(fmt, ...args) {
      let idx = 0;
      return toStr(fmt).replace(/%(\.(\d+))?([dfs])/g, (_, _dot, prec, kind) => {
        const val = args[idx++];
        if (kind === 'd') return String(Math.trunc(Number(val) || 0));
        if (kind === 'f') return (Number(val) || 0).toFixed(prec ? parseInt(prec, 10) : 6);
        return toStr(val);
      });
    },
    z_index(layer, offset) {
      const base = { base: 0, dropdown: 1000, sticky: 1100, overlay: 1200, modal: 1300, popover: 1400, toast: 1500, tooltip: 1600 };
      const b = base[String(layer || 'base')] ?? 0;
      return b + (Number(offset) || 0);
    },
    z_index_next(layer) {
      const store = (global.__lynZ || (global.__lynZ = {}));
      const key = String(layer || 'modal');
      const cur = store[key] !== undefined ? store[key] : rb.z_index(key, 0);
      const next = cur + 1;
      store[key] = next;
      return next;
    },
    z_index_release(layer, val) {
      const store = (global.__lynZ || (global.__lynZ = {}));
      const key = String(layer || 'modal');
      if (store[key] === val) store[key] = Math.max(rb.z_index(key, 0), val - 1);
      return null;
    },
    is_allowed(perm) {
      const raw = toStr(perm).trim().toLowerCase();
      if (!raw) return false;
      const wanted = raw.split(/[|,]+/).map((s) => s.trim()).filter(Boolean);
      if (!wanted.length) return false;
      const grants = lynPermissions();
      for (let i = 0; i < wanted.length; i++) {
        const needle = wanted[i];
        for (let j = 0; j < grants.length; j++) {
          const g = toStr(grants[j]).trim().toLowerCase();
          if (!g) continue;
          if (g === '*' || g === needle) return true;
          if (g.endsWith('.*') && needle.startsWith(g.slice(0, -1))) return true;
          if (g.endsWith(':*') && needle.startsWith(g.slice(0, -1))) return true;
        }
      }
      return false;
    }
  };

  return rb;
});
