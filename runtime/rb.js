/*
 * Ruby-in-the-browser stdlib for lyn-ruby (.lynr).
 * Parsed by runtime/build.mjs into runtime/dist/rb.json so pages ship ONLY the Ruby helpers they actually use.
 *
 * Blocks: a helper calls a block with what Ruby yields to it. An array element is one value (fn(v)), a hash pair one
 * [key, value] array (fn([k, v])), except where Ruby yields two values (Hash#select and #reject: fn(k, v);
 * each_with_index: fn(v, i)). The compiler gives a block with two or more parameters Ruby's argument rules: one
 * array yielded to it is spread over them (see yargs), so |k, v| and |(a, b), i| work as in Ruby.
 */
(({ php, global }) => {
  function isHash(v) {
    return v !== null && typeof v === 'object' && !Array.isArray(v);
  }
  // A hash's data, not one of the browser's objects (an element, an event, a Date, a Set), which isHash() lets through:
  // those have no keys of their own, so compared by contents any two of them would be equal
  function isPlainHash(v) {
    if (!isHash(v)) return false;
    const proto = Object.getPrototypeOf(v);
    return proto === Object.prototype || proto === null;
  }
  // An error a rescue can tell apart by its Ruby class (rescue ArgumentError): rbClass names it
  function rbError(cls, msg, Base) {
    const err = new (Base || Error)(msg);
    err.rbClass = cls;
    return err;
  }
  function rbClassOf(v) {
    if (v === null || v === undefined) return 'nil';
    if (typeof v === 'boolean') return String(v);
    if (typeof v === 'number') return Number.isInteger(v) ? 'Integer' : 'Float';
    if (typeof v === 'string') return 'String';
    if (Array.isArray(v)) return 'Array';
    return typeof v === 'function' ? 'Proc' : isPlainHash(v) ? 'Hash' : 'Object';
  }
  // What Ruby says when a value doesn't have the method; `hint` is a way out
  function noMethod(v, name, hint) {
    const cls = rbClassOf(v);
    throw rbError('NoMethodError', "undefined method '" + name + "' for " + (/^[a-z]/.test(cls) ? cls : 'an instance of ' + cls) + (hint ? ' (' + hint + ')' : ''), TypeError);
  }
  function noConversion(v, into, hint) {
    throw rbError('TypeError', 'no implicit conversion of ' + rbClassOf(v) + ' into ' + into + (hint ? ' (' + hint + ')' : ''), TypeError);
  }
  // A list's index: a whole number, from the end when negative. Ruby has nothing else in list[...]
  function listIndex(list, k) {
    if (typeof k !== 'number') noConversion(k, 'Integer', 'a list is read and written by position, list[0]; names are for a hash');
    const i = Math.trunc(k);
    return i < 0 ? list.length + i : i;
  }
  function toStr(v) {
    return v === null || v === undefined ? '' : String(v);
  }
  function isTruthy(v) {
    return v !== false && v !== null && v !== undefined;
  }
  // A string's characters as Ruby counts them: an emoji (two UTF-16 units) is one
  function codePoints(s) {
    return /[\uD800-\uDFFF]/.test(s) ? Array.from(s) : s.split('');
  }

  // A Ruby hash is a JS object whose own keys are its keys. Anything else an object answers to (__proto__,
  // constructor, toString) is JavaScript's: reading it as a key and writing into what came back would change
  // every object on the page (prototype pollution: h[k1][k2] = v with k1 = "__proto__" from data).
  function hasOwn(o, k) {
    return Object.prototype.hasOwnProperty.call(o, k);
  }

  // Key order. A Ruby hash keeps its keys in the order they were added, but a JS object lists its integer-like keys
  // ('10', '2') first, in ascending order: {"b" => 1, "10" => 2, "2" => 3} would loop as 2, 10, b. lyn.js keeps each
  // map's real order (php.ownKeys, php.setKey, php.delKey; see ORDER there), and these helpers read, write and build
  // hashes through it, never with Object.keys/entries/values, a {...spread} or Object.assign.
  function hashKeys(h) {
    return php && php.ownKeys ? php.ownKeys(h) : Object.keys(h);
  }
  // h[k] = v, the key going last when it is new; '__proto__' is a key like any other, as JSON.parse makes it
  function hashSet(h, k, v) {
    if (php && php.setKey) php.setKey(h, k, v);
    else if (k === '__proto__') Object.defineProperty(h, k, { value: v, writable: true, enumerable: true, configurable: true });
    else h[k] = v;
  }
  function hashDelete(h, k) {
    if (php && php.delKey) php.delKey(h, k);
    else delete h[k];
  }
  // A new hash with h's pairs that keep(key, value) accepts, in h's order
  function hashFilter(h, keep) {
    const out = {};
    for (const k of hashKeys(h)) {
      if (keep(k, h[k])) hashSet(out, k, h[k]);
    }
    return out;
  }
  // What each yields: an array's elements, a hash's [key, value] pairs. Ruby raises for anything else
  function rbIter(col) {
    if (Array.isArray(col)) return col;
    if (isHash(col)) return hashKeys(col).map((k) => [k, col[k]]);
    throw new TypeError("undefined method 'each' for " + (col === null || col === undefined ? 'nil' : typeof col));
  }
  // Ruby's ==: arrays and hashes by their contents (a hash's order doesn't count), anything else as ===
  // (e.target == e.currentTarget: the same element or not)
  function rbEqual(a, b) {
    if (a === b) return true;
    if (Array.isArray(a)) {
      if (!Array.isArray(b) || a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) if (!rbEqual(a[i], b[i])) return false;
      return true;
    }
    if (isPlainHash(a) && isPlainHash(b)) {
      const ka = Object.keys(a);
      if (ka.length !== Object.keys(b).length) return false;
      for (const k of ka) if (!hasOwn(b, k) || !rbEqual(a[k], b[k])) return false;
      return true;
    }
    return false;
  }
  // Strings in Ruby's order, which is their code points' (UTF-8 bytes'): JS compares UTF-16 units, which puts an
  // emoji or 𝒳 (a surrogate pair, D800-DFFF) before ｚ (FF5A)
  function cpCompare(a, b) {
    const n = Math.min(a.length, b.length);
    for (let i = 0; i < n; i++) {
      let x = a.charCodeAt(i);
      let y = b.charCodeAt(i);
      if (x === y) continue;
      if (x >= 0xd800) x += x <= 0xdfff ? 0x2000 : -0x800;
      if (y >= 0xd800) y += y <= 0xdfff ? 0x2000 : -0x800;
      return x < y ? -1 : 1;
    }
    return a.length === b.length ? 0 : a.length < b.length ? -1 : 1;
  }
  // Ruby's <=> for sorting: numbers, strings by code point, arrays element by element. Values of different types
  // can't be compared in Ruby (it raises); here they keep their order (see docs/browser-stdlib.md)
  function rbCmp(a, b) {
    if (typeof a === 'string' && typeof b === 'string') return cpCompare(a, b);
    if (Array.isArray(a) && Array.isArray(b)) {
      const n = Math.min(a.length, b.length);
      for (let i = 0; i < n; i++) {
        const c = rbCmp(a[i], b[i]);
        if (c !== 0) return c;
      }
      return a.length === b.length ? 0 : a.length < b.length ? -1 : 1;
    }
    return a < b ? -1 : a > b ? 1 : 0;
  }
  // A number as Ruby's to_s writes it. An integer-valued number is written as an Integer: JSON gives the browser 2
  // for both 2 and 2.0, so which one it was is lost (see docs/browser-stdlib.md). -0 can only be a Float.
  function rbNum(n) {
    if (Number.isNaN(n)) return 'NaN';
    if (n === Infinity) return 'Infinity';
    if (n === -Infinity) return '-Infinity';
    if (Object.is(n, -0)) return '-0.0';
    if (Number.isInteger(n)) {
      if (Math.abs(n) < 1e21) return String(n);
      // 1e+25 as 10000000000000000000000000: the shortest digits that are this number, then zeros
      const [m, e] = n.toExponential().split('e');
      const ds = m.replace('-', '').replace('.', '');
      return (n < 0 ? '-' : '') + ds + '0'.repeat(Number(e) + 1 - ds.length);
    }
    const parts = n.toExponential().split('e');
    const neg = n < 0;
    const digits = parts[0].replace('-', '').replace('.', '');
    const decpt = Number(parts[1]) + 1;
    let out;
    if (decpt > 0 && (decpt < 16 || (decpt === 16 && digits.length > 16))) {
      out = digits.length <= decpt ? digits + '0'.repeat(decpt - digits.length) + '.0' : digits.slice(0, decpt) + '.' + digits.slice(decpt);
    } else if (decpt <= 0 && decpt > -4) {
      out = '0.' + '0'.repeat(-decpt) + digits;
    } else {
      const e = decpt - 1;
      out = digits[0] + '.' + (digits.length > 1 ? digits.slice(1) : '0') + 'e' + (e < 0 ? '-' : '+') + String(Math.abs(e)).padStart(2, '0');
    }
    return (neg ? '-' : '') + out;
  }
  // A string as Ruby's String#inspect writes it
  function inspectStr(s) {
    let out = '"';
    for (const ch of String(s)) {
      const c = ch.codePointAt(0);
      if (ch === '"' || ch === '\\') out += '\\' + ch;
      else if (ch === '\n') out += '\\n';
      else if (ch === '\t') out += '\\t';
      else if (ch === '\r') out += '\\r';
      else if (ch === '\f') out += '\\f';
      else if (ch === '\v') out += '\\v';
      else if (c === 8) out += '\\b';
      else if (c === 7) out += '\\a';
      else if (c === 27) out += '\\e';
      else if (ch === '#') out += '#';
      else if (/[\p{Cc}\p{Cf}\p{Co}\p{Cn}\p{Zl}\p{Zp}\p{Cs}]/u.test(ch)) {
        out += c > 0xffff ? '\\u{' + c.toString(16).toUpperCase() + '}' : '\\u' + c.toString(16).toUpperCase().padStart(4, '0');
      } else out += ch;
    }
    // "#{", "#$" and "#@" would interpolate when read back
    return out.replace(/#(?=[{$@])/g, '\\#') + '"';
  }
  // Ruby's inspect (p, %p, an array or a hash in "#{...}")
  function rbInspect(v) {
    if (v === null || v === undefined) return 'nil';
    if (typeof v === 'string') return inspectStr(v);
    if (typeof v === 'number') return rbNum(v);
    if (typeof v === 'boolean') return String(v);
    if (Array.isArray(v)) return '[' + v.map(rbInspect).join(', ') + ']';
    if (isPlainHash(v)) {
      const keys = hashKeys(v);
      return keys.length ? '{' + keys.map((k) => inspectStr(k) + ' => ' + rbInspect(v[k])).join(', ') + '}' : '{}';
    }
    return String(v);
  }
  // Ruby's to_s: "" for nil, an array or a hash as inspect writes it ("#{[1, nil]}" is "[1, nil]")
  function rbToS(v) {
    if (v === null || v === undefined) return '';
    if (typeof v === 'string') return v;
    if (typeof v === 'number') return rbNum(v);
    if (Array.isArray(v) || isPlainHash(v)) return rbInspect(v);
    return String(v);
  }
  // The digits Ruby's sprintf prints for a (> 0, finite): BSD__dtoa (David Gay's dtoa, as Ruby ships it) in mode 3
  // (ndigits after the point, %f) or mode 2 (ndigits significant digits, %e and %g). { digits, decpt }: the digits
  // without trailing zeros (mostly) and where the point goes. Ruby rounds a value within rounding error of a half to
  // even ("%.2f" % 2.675 and % 0.015 are "2.68" and "0.02", "%.2f" % 2.665 is "2.66"), which is why this follows
  // dtoa's floating-point fast path step by step: JavaScript's doubles give the same results as C's.
  function dtoaRb(a, mode, ndigits) {
    const TENS = [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22];
    const BIGTENS = [1e16, 1e32, 1e64, 1e128, 1e256];
    const view = new DataView(new ArrayBuffer(8));
    view.setFloat64(0, a);
    const hi = view.getUint32(0);
    const bexp = (hi >>> 20) & 0x7ff;
    if (bexp === 0) return exactDigits(a, mode, ndigits); // subnormal
    view.setUint32(0, (hi & 0xfffff) | 0x3ff00000);
    const d2 = view.getFloat64(0);
    const ds = (d2 - 1.5) * 0.289529654602168 + 0.1760912590558 + (bexp - 1023) * 0.301029995663981;
    let k = Math.trunc(ds);
    if (ds < 0 && ds !== k) k--;
    let kCheck = true;
    if (k >= 0 && k <= 22) {
      if (a < TENS[k]) k--;
      kCheck = false;
    }
    let ilim;
    let ilim1;
    if (mode === 2) {
      if (ndigits <= 0) ndigits = 1;
      ilim = ilim1 = ndigits;
    } else {
      ilim = ndigits + k + 1;
      ilim1 = ilim - 1;
    }
    if (ilim < 0 || ilim > 14) return exactDigits(a, mode, ndigits);
    // Try to get by with floating-point arithmetic
    let u = a;
    let ieps = 2;
    let i = 0;
    if (k > 0) {
      let tens = TENS[k & 0xf];
      let j = k >> 4;
      if (j & 0x10) {
        j &= 0xf;
        u /= BIGTENS[4];
        ieps++;
      }
      for (; j; j >>= 1, i++) {
        if (j & 1) {
          ieps++;
          tens *= BIGTENS[i];
        }
      }
      u /= tens;
    } else if (k < 0) {
      const j1 = -k;
      u *= TENS[j1 & 0xf];
      for (let j = j1 >> 4; j; j >>= 1, i++) {
        if (j & 1) {
          ieps++;
          u *= BIGTENS[i];
        }
      }
    }
    if (kCheck && u < 1 && ilim > 0) {
      if (ilim1 <= 0) return exactDigits(a, mode, ndigits);
      ilim = ilim1;
      k--;
      u *= 10;
      ieps++;
    }
    let eps = (ieps * u + 7) * Math.pow(2, -52);
    if (ilim === 0) {
      u -= 5;
      if (u > eps) return { digits: '1', decpt: k + 2 };
      if (u < -eps) return { digits: '', decpt: -ndigits };
      return exactDigits(a, mode, ndigits);
    }
    eps *= TENS[ilim - 1];
    let s = '';
    for (let n = 1; ; n++, u *= 10) {
      const L = Math.trunc(u);
      u -= L;
      if (!u) ilim = n;
      s += String(L);
      if (n === ilim) {
        if (u > 0.5 + eps) return bumpDigits(s, k);
        if (u < 0.5 - eps) return { digits: s.replace(/0+$/, ''), decpt: k + 1 };
        // Within rounding error of a half: to even. Ruby then checks the exact value, and keeps the trailing zeros
        // when it is a half or more ("%.3g" % 4.905 is "4.90", "%.3g" % 1.605 is "1.6")
        if ((s.charCodeAt(s.length - 1) - 48) & 1) return bumpDigits(s, k);
        return { digits: exactHalfOrMore(a, ilim - 1 - k) ? s : s.replace(/0+$/, ''), decpt: k + 1 };
      }
    }
  }
  // s rounded up in its last digit: trailing nines go, and 99 becomes 1 a place higher
  function bumpDigits(s, k) {
    const t = s.replace(/9+$/, '');
    if (t === '') return { digits: '1', decpt: k + 2 };
    return { digits: t.slice(0, -1) + String.fromCharCode(t.charCodeAt(t.length - 1) + 1), decpt: k + 1 };
  }
  // a (finite, >= 0) as m * 2^e, m and e whole (m a BigInt)
  function exactParts(a) {
    const view = new DataView(new ArrayBuffer(8));
    view.setFloat64(0, a);
    const hi = view.getUint32(0);
    const lo = view.getUint32(4);
    const bexp = (hi >>> 20) & 0x7ff;
    let m = (BigInt(hi & 0xfffff) << 32n) | BigInt(lo);
    let e = -1074;
    if (bexp !== 0) {
      m |= 1n << 52n;
      e = bexp - 1075;
    }
    return { m, e };
  }
  // Whether the fraction of a * 10^p is at least a half, exactly
  function exactHalfOrMore(a, p) {
    const { m, e } = exactParts(a);
    let num = m;
    let den = 1n;
    if (e >= 0) num <<= BigInt(e);
    else den <<= BigInt(-e);
    if (p >= 0) num *= 10n ** BigInt(p);
    else den *= 10n ** BigInt(-p);
    return (num % den) * 2n >= den;
  }
  // dtoa's exact path: a times a power of ten as a whole number, rounded half to even, with BigInt
  function exactDigits(a, mode, ndigits) {
    const { m, e } = exactParts(a);
    // round(a * 10^p) for a whole p, half to even
    const scaled = (p) => {
      let num = m;
      let den = 1n;
      if (e >= 0) num <<= BigInt(e);
      else den <<= BigInt(-e);
      if (p >= 0) num *= 10n ** BigInt(p);
      else den *= 10n ** BigInt(-p);
      let q = num / den;
      const r2 = (num % den) * 2n;
      if (r2 > den || (r2 === den && q % 2n === 1n)) q += 1n;
      return q;
    };
    if (mode === 3) {
      const n = scaled(ndigits);
      if (n === 0n) return { digits: '', decpt: -ndigits };
      const digits = n.toString();
      return { digits: digits.replace(/0+$/, ''), decpt: digits.length - ndigits };
    }
    // The power of ten of the first digit, exactly
    let k = Math.floor(Math.log10(a));
    const atLeast = (p) => scaled(-p) >= 1n && (() => {
      let num = m;
      let den = 1n;
      if (e >= 0) num <<= BigInt(e);
      else den <<= BigInt(-e);
      if (p >= 0) den *= 10n ** BigInt(p);
      else num *= 10n ** BigInt(-p);
      return num >= den;
    })();
    while (!atLeast(k)) k--;
    while (atLeast(k + 1)) k++;
    let digits = scaled(ndigits - 1 - k).toString();
    if (digits.length > ndigits) {
      digits = digits.slice(0, ndigits);
      k++;
    }
    return { digits: digits.replace(/0+$/, ''), decpt: k + 1 };
  }
  // a (>= 0, finite) with prec digits after the point, as Ruby's "%.<prec>f" writes it
  function fixedDigits(a, prec) {
    const r = a === 0 ? { digits: '', decpt: 0 } : dtoaRb(a, 3, prec);
    let int;
    let frac;
    if (r.digits === '') {
      int = '0';
      frac = '';
    } else if (r.decpt <= 0) {
      int = '0';
      frac = '0'.repeat(-r.decpt) + r.digits;
    } else {
      int = r.digits.slice(0, r.decpt).padEnd(r.decpt, '0');
      frac = r.digits.slice(r.decpt);
    }
    return prec > 0 ? int + '.' + frac.padEnd(prec, '0') : int;
  }
  // a (>= 0, finite) as d.ddde+XX with prec digits after the point ("%.<prec>e")
  function expDigits(a, prec) {
    const r = a === 0 ? { digits: '0', decpt: 1 } : dtoaRb(a, 2, prec + 1);
    const digits = r.digits.padEnd(prec + 1, '0');
    const e = r.decpt - 1;
    return digits[0] + (prec > 0 ? '.' + digits.slice(1) : '') + 'e' + (e < 0 ? '-' : '+') + String(Math.abs(e)).padStart(2, '0');
  }
  // "%g": %e or %f for prec significant digits, whichever suits the exponent, without padding zeros unless alt (#)
  function generalDigits(a, prec, alt) {
    const p = prec === null ? 6 : prec === 0 ? 1 : prec;
    const r = a === 0 ? { digits: '0', decpt: 1 } : dtoaRb(a, 2, p);
    const digits = alt ? r.digits.padEnd(p, '0') : r.digits;
    const expt = r.decpt;
    if (expt <= -4 || expt > p) {
      const e = expt - 1;
      return digits[0] + (digits.length > 1 || alt ? '.' + digits.slice(1) : '') + 'e' + (e < 0 ? '-' : '+') + String(Math.abs(e)).padStart(2, '0');
    }
    if (expt >= digits.length) return digits + '0'.repeat(expt - digits.length) + (alt ? '.' : '');
    if (expt > 0) return digits.slice(0, expt) + '.' + digits.slice(expt);
    return '0.' + '0'.repeat(-expt) + digits;
  }
  // Characters of a string, as Ruby counts them for widths and %.3s
  function cpLength(s) {
    return codePoints(s).length;
  }
  // One %-conversion of sprintf
  function convert(type, v, flags, width, prec) {
    const left = flags.includes('-');
    let sign = '';
    let prefix = '';
    let body;
    let numeric = true;
    const num = (x, int) => {
      if (x === null || x === undefined || typeof x === 'boolean') throw rbError('TypeError', "can't convert " + (x === null || x === undefined ? 'nil' : x) + ' into ' + (int ? 'Integer' : 'Float'), TypeError);
      const n = typeof x === 'number' ? x : Number(String(x).replace(/_/g, ''));
      if (typeof x !== 'number' && (String(x).trim() === '' || Number.isNaN(n))) throw rbError('ArgumentError', 'invalid value for ' + (int ? 'Integer' : 'Float') + '(): ' + rbInspect(x));
      return n;
    };
    switch (type) {
      case 'd': case 'i': case 'u': {
        const n = Math.trunc(num(v, true));
        if (!Number.isFinite(n)) throw rbError('FloatDomainError', rbNum(n));
        if (n < 0) sign = '-';
        body = Math.abs(n) < 1e21 ? String(Math.abs(n)) : BigInt(Math.abs(n)).toString();
        if (prec !== null) body = body.padStart(prec, '0');
        break;
      }
      case 'f': case 'e': case 'E': case 'g': case 'G': {
        const n = num(v, false);
        if (n < 0 || Object.is(n, -0)) sign = '-';
        const a = Math.abs(n);
        if (Number.isNaN(n)) {
          body = 'NaN';
          numeric = false;
        } else if (!Number.isFinite(a)) {
          body = 'Inf';
          numeric = false;
        } else if (type === 'f') {
          body = fixedDigits(a, prec === null ? 6 : prec);
          if (flags.includes('#') && !body.includes('.')) body += '.';
        } else if (type === 'e' || type === 'E') {
          body = expDigits(a, prec === null ? 6 : prec);
        } else {
          body = generalDigits(a, prec, flags.includes('#'));
        }
        if (type === 'E' || type === 'G') body = body.toUpperCase();
        break;
      }
      case 'x': case 'X': case 'o': case 'b': case 'B': {
        const n = Math.trunc(num(v, true));
        const base = type === 'o' ? 8 : type === 'b' || type === 'B' ? 2 : 16;
        const big = BigInt(n);
        if (n < 0 && !flags.includes('+') && !flags.includes(' ')) {
          // Ruby writes a negative number in two's complement, with ".." for the endless leading ones: "%x" % -7 is "..f9"
          const width = (-big).toString(base).length + 1;
          const top = (BigInt(base) - 1n).toString(base);
          body = '..' + (BigInt(base) ** BigInt(width) + big).toString(base).replace(new RegExp('^' + top + '+'), top);
        } else {
          if (n < 0) sign = '-';
          body = (big < 0n ? -big : big).toString(base);
          if (prec !== null) body = body.padStart(prec, '0');
        }
        if (type === 'X') body = body.toUpperCase();
        if (flags.includes('#') && n !== 0) prefix = type === 'o' ? '0' : '0' + type;
        break;
      }
      case 'c':
        body = typeof v === 'number' ? String.fromCodePoint(v) : codePoints(rbToS(v))[0] || '';
        numeric = false;
        break;
      case 's': case 'p':
        body = type === 's' ? rbToS(v) : rbInspect(v);
        if (prec !== null) body = codePoints(body).slice(0, prec).join('');
        numeric = false;
        break;
      default:
        throw rbError('ArgumentError', 'malformed format string - %' + (type === undefined ? '' : type));
    }
    if (numeric && !sign) sign = flags.includes('+') ? '+' : flags.includes(' ') ? ' ' : '';
    if (width !== null && numeric && flags.includes('0') && !left && !((type === 'd' || type === 'i' || type === 'u') && prec !== null)) {
      body = body.padStart(width - sign.length - prefix.length, '0');
    }
    const out = sign + prefix + body;
    const pad = width === null ? 0 : width - cpLength(out);
    if (pad <= 0) return out;
    return left ? out + ' '.repeat(pad) : ' '.repeat(pad) + out;
  }
  // A replacement string's \1, \0, \&, \k<name>, \`, \' and \\, as Ruby's sub and gsub read them
  function expandRepl(repl, match, groups, named, pre, post) {
    return repl.replace(/\\(?:(\d)|k<([^>]*)>|([&`'\\]))/g, (all, digit, name, sym) => {
      if (digit !== undefined) {
        const g = digit === '0' ? match : groups[Number(digit) - 1];
        return g === undefined || g === null ? '' : g;
      }
      if (name !== undefined) return named && hasOwn(named, name) && named[name] !== undefined ? named[name] : '';
      if (sym === '&') return match;
      if (sym === '`') return pre;
      if (sym === "'") return post;
      return '\\';
    });
  }
  // sub and gsub: the replacement is never read as JavaScript's ($1, $&), but as Ruby's (a string with \1, a hash,
  // or a block). A string pattern matches as it is.
  function replaceRb(s, pattern, repl, all) {
    const t = toStr(s);
    let re;
    if (pattern instanceof RegExp) {
      const flags = pattern.flags.replace('g', '');
      re = new RegExp(pattern.source, all ? flags + 'g' : flags);
    } else {
      re = new RegExp(toStr(pattern).replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), all ? 'g' : '');
    }
    return t.replace(re, function (match) {
      const args = Array.prototype.slice.call(arguments, 1);
      const named = typeof args[args.length - 1] === 'object' ? args.pop() : undefined;
      const str = args.pop();
      const offset = args.pop();
      if (typeof repl === 'function') return rbToS(repl(match));
      if (isHash(repl)) return hasOwn(repl, match) ? rbToS(repl[match]) : '';
      return expandRepl(toStr(repl), match, args, named, str.slice(0, offset), str.slice(offset + match.length));
    });
  }
  // Ruby's whitespace for strip and split: NUL (strip only), tab, line feed, vertical tab, form feed, return, space.
  // Not JavaScript's \s, which takes in a no-break space and the Unicode spaces too.
  function rstripRb(t) {
    return t.replace(/[\0\t\n\v\f\r ]+$/, '');
  }
  function lstripRb(t) {
    return t.replace(/^[\0\t\n\v\f\r ]+/, '');
  }
  // A string padded to width characters, as ljust/rjust/center do
  function padRb(s, width, pad, where) {
    const t = toStr(s);
    const fill = pad === undefined ? ' ' : toStr(pad);
    const n = Number(width) - cpLength(t);
    if (n <= 0 || fill === '') return t;
    const make = (k) => {
      const chars = codePoints(fill);
      let out = '';
      for (let i = 0; i < k; i++) out += chars[i % chars.length];
      return out;
    };
    if (where === 'left') return t + make(n);
    if (where === 'right') return make(n) + t;
    const l = Math.floor(n / 2);
    return make(l) + t + make(n - l);
  }
  // Not just any value: an element with id="__lynZ" is window.__lynZ until something is assigned there
  function zStore() {
    const z = global.__lynZ;
    if (!z || Object.getPrototypeOf(z) !== Object.prototype) global.__lynZ = {};
    return global.__lynZ;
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
        const chars = codePoints(o);
        const i = Number(k);
        if (!Number.isInteger(i)) return null;
        const c = chars[i < 0 ? chars.length + i : i];
        return c === undefined ? null : c;
      }
      if (typeof o !== 'object') return null;
      if (Array.isArray(o)) k = listIndex(o, k);
      const v = hasOwn(o, k) ? o[k] : undefined;
      return v === undefined ? null : v;
    },
    // h[k] = v in browser code: '__proto__' is a key like any other, as JSON.parse makes it
    aset(o, k, v) {
      if (o === null || typeof o !== 'object') noMethod(o, '[]=');
      if (Array.isArray(o)) {
        const i = listIndex(o, k);
        if (i < 0) throw rbError('IndexError', 'index ' + Math.trunc(k) + ' too small for array; minimum: -' + o.length);
        while (o.length < i) o.push(null);
        o[i] = v;
      } else hashSet(o, k, v);
      return v;
    },
    truthy(v) {
      return v !== false && v !== null && v !== undefined;
    },
    // "#{v}": Ruby's to_s ("#{[1, nil]}" is "[1, nil]", "#{nil}" is "")
    str(v) {
      return rbToS(v);
    },
    // What markup shows for a value, as the server writes it: a number as Ruby prints it, a hash as inspect does.
    // Arrays are lists of children (their parts are shown one after the other), elements stay elements.
    text(v) {
      if (typeof v === 'number') return rbNum(v);
      if (Array.isArray(v)) return v.map(rb.text);
      if (isPlainHash(v)) return rbInspect(v);
      return v;
    },
    inspect(v) {
      return rbInspect(v);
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
      return lstripRb(rstripRb(toStr(s)));
    },
    lstrip(s) {
      return lstripRb(toStr(s));
    },
    rstrip(s) {
      return rstripRb(toStr(s));
    },
    chomp(s, sep) {
      const t = toStr(s);
      if (sep === undefined) return t.replace(/(?:\r\n|\r|\n)$/, '');
      return sep !== '' && t.endsWith(sep) ? t.slice(0, -sep.length) : t;
    },
    ljust(s, width, pad) {
      return padRb(s, width, pad, 'left');
    },
    rjust(s, width, pad) {
      return padRb(s, width, pad, 'right');
    },
    center(s, width, pad) {
      return padRb(s, width, pad, 'center');
    },
    length(v) {
      if (v === null || v === undefined) return 0;
      if (typeof v === 'string') return codePoints(v).length; // Ruby counts characters: an emoji is 1, not 2
      if (Array.isArray(v)) return v.length;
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
      if (Array.isArray(target)) return target.some((x) => rbEqual(x, item));
      if (isHash(target)) return Object.prototype.hasOwnProperty.call(target, String(item));
      return false;
    },
    start_with(s, ...prefixes) {
      const t = toStr(s);
      return prefixes.some((p) => (p instanceof RegExp ? new RegExp('^(?:' + p.source + ')', p.flags.replace('g', '')).test(t) : t.startsWith(toStr(p))));
    },
    end_with(s, ...suffixes) {
      const t = toStr(s);
      return suffixes.some((p) => t.endsWith(toStr(p)));
    },
    split(s, sep, limit) {
      const t = toStr(s);
      let parts;
      if (sep === undefined || sep === null || sep === ' ') {
        // Runs of whitespace (Ruby's: not a no-break space), the leading ones ignored
        const rest = t.replace(/^[\t\n\v\f\r ]+/, '');
        if (rest === '') return [];
        if (limit !== undefined && limit > 0) {
          parts = [];
          let from = 0;
          const re = /[\t\n\v\f\r ]+/g;
          let m;
          while (parts.length < limit - 1 && (m = re.exec(rest)) !== null) {
            parts.push(rest.slice(from, m.index));
            from = m.index + m[0].length;
          }
          parts.push(rest.slice(from));
          return parts;
        }
        parts = rest.split(/[\t\n\v\f\r ]+/);
      } else if (sep === '') {
        parts = Array.from(t); // its characters (an emoji is one)
        if (limit !== undefined && limit > 0 && parts.length > limit) parts = parts.slice(0, limit - 1).concat(parts.slice(limit - 1).join(''));
        return parts;
      } else if (sep instanceof RegExp) {
        const re = new RegExp(sep.source, sep.flags.replace('g', ''));
        if (limit !== undefined && limit > 0) {
          parts = [];
          const g = new RegExp(sep.source, sep.flags.replace('g', '') + 'g');
          let from = 0;
          let m;
          while (parts.length < limit - 1 && (m = g.exec(t)) !== null) {
            if (m[0] === '') {
              g.lastIndex++;
              continue;
            }
            parts.push(t.slice(from, m.index), ...m.slice(1).filter((x) => x !== undefined));
            from = m.index + m[0].length;
          }
          parts.push(t.slice(from));
          return parts;
        }
        parts = t.split(re);
      } else if (limit !== undefined && limit > 0) {
        // Ruby's limit: at most that many fields, the last one holding the rest
        parts = t.split(sep);
        return parts.length <= limit ? parts : parts.slice(0, limit - 1).concat(parts.slice(limit - 1).join(sep));
      } else {
        parts = t.split(sep);
      }
      if (limit === undefined || limit === 0) {
        while (parts.length && parts[parts.length - 1] === '') parts.pop(); // Ruby drops trailing empty fields
      }
      return parts;
    },
    join(arr, sep) {
      return Array.isArray(arr) ? arr.map((x) => (Array.isArray(x) ? rb.join(x, sep) : rbToS(x))).join(sep === undefined || sep === null ? '' : String(sep)) : '';
    },
    gsub(s, pattern, repl) {
      return replaceRb(s, pattern, repl, true);
    },
    sub(s, pattern, repl) {
      return replaceRb(s, pattern, repl, false);
    },
    // str.scan(/re/): the matches, or with groups an array of each match's groups
    scan(s, pattern, fn) {
      const t = toStr(s);
      const re = pattern instanceof RegExp
        ? new RegExp(pattern.source, pattern.flags.replace('g', '') + 'g')
        : new RegExp(toStr(pattern).replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'g');
      const out = [];
      let m;
      while ((m = re.exec(t)) !== null) {
        if (m[0] === '') re.lastIndex++;
        const item = m.length > 1 ? m.slice(1).map((g) => (g === undefined ? null : g)) : m[0];
        out.push(item);
        if (fn) fn(item);
      }
      return fn ? t : out;
    },
    // str.match?(re), and str =~ re (the character index of the match, or nil)
    match_p(s, pattern) {
      if (s === null || s === undefined) return false;
      const re = pattern instanceof RegExp ? new RegExp(pattern.source, pattern.flags.replace('g', '')) : new RegExp(toStr(pattern));
      return re.test(toStr(s));
    },
    match_at(s, pattern) {
      if (s === null || s === undefined) return null;
      const t = toStr(s);
      const re = pattern instanceof RegExp ? new RegExp(pattern.source, pattern.flags.replace('g', '')) : new RegExp(toStr(pattern));
      const m = re.exec(t);
      return m ? codePoints(t.slice(0, m.index)).length : null;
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
        const s = typeof v === 'string' ? codePoints(v) : v;
        const n = s.length;
        const i = start < 0 ? n + start : start;
        if (len === undefined) return i < 0 || s[i] === undefined ? null : s[i];
        if (i < 0 || i > n || len < 0) return null;
        const out = s.slice(i, i + len);
        return typeof v === 'string' ? out.join('') : out;
      }
      return null;
    },
    // v[a..b], v[a...b], v[a..] (b null): the part a range picks, nil when it starts past the end
    slice_range(v, a, b, exclusive) {
      if (typeof v !== 'string' && !Array.isArray(v)) return null;
      const n = typeof v === 'string' ? codePoints(v).length : v.length;
      let from = a === null || a === undefined ? 0 : a;
      if (from < 0) from += n;
      if (from < 0 || from > n) return null;
      let to = b === null || b === undefined ? n - 1 : b < 0 ? b + n : b;
      if (exclusive && b !== null && b !== undefined) to -= 1;
      return rb.slice(v, from, Math.max(0, to - from + 1));
    },
    index(v, needle) {
      if (typeof v === 'string') {
        if (needle instanceof RegExp) return rb.match_at(v, needle);
        const idx = v.indexOf(toStr(needle));
        return idx === -1 ? null : codePoints(v.slice(0, idx)).length;
      }
      if (Array.isArray(v)) {
        const idx = v.findIndex((x) => rbEqual(x, needle));
        return idx === -1 ? null : idx;
      }
      return null;
    },
    // Ruby's to_i: leading whitespace, a sign, digits with single underscores ("1_000" is 1000); 0 when none
    to_i(v, base) {
      if (typeof v === 'number') {
        if (!Number.isFinite(v)) throw rbError('FloatDomainError', rbNum(v));
        return Math.trunc(v) || 0;
      }
      if (v === null || v === undefined) return 0;
      const t = toStr(v);
      if (base !== undefined && base !== 10) {
        const n = parseInt(t.trim().replace(/_/g, ''), base);
        return n || 0;
      }
      const m = /^[\t\n\v\f\r ]*([+-]?)(\d+(?:_\d+)*)/.exec(t);
      return m ? Number(m[1] + m[2].replace(/_/g, '')) || 0 : 0;
    },
    // Ruby's to_f: as to_i, with a fraction and an exponent ("1.5e3"); never Infinity from "Infinity"
    to_f(v) {
      if (typeof v === 'number') return v;
      if (v === null || v === undefined) return 0.0;
      const m = /^[\t\n\v\f\r ]*([+-]?(?:\d+(?:_\d+)*(?:\.(?:\d+(?:_\d+)*)?)?|\.\d+(?:_\d+)*)(?:[eE][+-]?\d+(?:_\d+)*)?)/.exec(toStr(v));
      if (!m) return 0.0;
      const n = Number(m[1].replace(/_/g, ''));
      return Number.isNaN(n) ? 0.0 : n;
    },
    to_s(v, base) {
      if (typeof v === 'number' && base !== undefined) return v.toString(base);
      return rbToS(v);
    },
    // list.to_a, hash.to_a (its [key, value] pairs), nil.to_a ([])
    to_a(v) {
      if (v === null || v === undefined) return [];
      return Array.isArray(v) ? v : rbIter(v);
    },
    // [[k, v], ...].to_h, or with a block giving each pair
    to_h(v, fn) {
      if (isHash(v) && !fn) return v;
      const out = {};
      for (const item of rbIter(v)) {
        const pair = fn ? fn(item) : item;
        if (!Array.isArray(pair) || pair.length !== 2) throw new TypeError('wrong element type (expected array of 2)');
        hashSet(out, String(pair[0]), pair[1]);
      }
      return out;
    },
    abs(n) {
      return Math.abs(Number(n) || 0);
    },
    // Ruby rounds halves away from zero ((-2.5).round is -3), and with digits as Float#round does: 2.675.round(2)
    // is 2.68, though 2.675 is a hair under it as a double
    round(n, digits) {
      const v = Number(n) || 0;
      const away = (x) => (x < 0 ? -Math.round(-x) : Math.round(x));
      if (!digits) return away(v) || 0;
      if (digits < 0) {
        const p = Math.pow(10, -digits);
        return away(Math.trunc(v) / p) * p;
      }
      const p = Math.pow(10, digits);
      let f = away(v * p);
      if (v > 0 && (f + 0.5) / p <= v) f += 1;
      if (v < 0 && (f - 0.5) / p >= v) f -= 1;
      return f / p;
    },
    // a % b: the result takes the divisor's sign, as in Ruby (-7 % 3 is 2); a string on the left is a format
    mod(a, b) {
      if (typeof a === 'string') return rb.format(a, ...(Array.isArray(b) ? b : [b]));
      const r = a % b;
      return r !== 0 && r < 0 !== b < 0 ? r + b : r;
    },
    // a + b: arrays join (Ruby's [1] + [2]), anything else as JavaScript's +
    plus(a, b) {
      return Array.isArray(a) && Array.isArray(b) ? a.concat(b) : a + b;
    },
    // a - b: an array without b's elements (Ruby's [1, 2, 1] - [1] is [2]), numbers subtract
    minus(a, b) {
      if (Array.isArray(a) && Array.isArray(b)) return a.filter((x) => !b.some((y) => rbEqual(x, y)));
      return a - b;
    },
    // list << item (in place) and str << more (a new string: the compiler assigns it back; a number is a character)
    push(col, v) {
      if (Array.isArray(col)) {
        col.push(v);
        return col;
      }
      if (typeof col === 'string') {
        if (typeof v === 'string') return col + v;
        if (Number.isInteger(v) && v >= 0 && v <= 0x10ffff) return col + String.fromCodePoint(v);
        return noConversion(v, 'String', 'write str << value.to_s');
      }
      if (Number.isInteger(col) && Number.isInteger(v)) return Math.floor(col * Math.pow(2, v));
      return noMethod(col, '<<', isPlainHash(col) ? 'a hash gets a key with hash[key] = value' : '');
    },
    // a <=> b: -1, 0 or 1, nil for values that can't be compared
    // a < b and the like: two strings by code point, as Ruby compares them (JavaScript's < compares UTF-16 units,
    // which puts "\u{1F600}" before "\uFF5E"); anything else as JavaScript does
    lt(a, b) {
      return typeof a === 'string' && typeof b === 'string' ? cpCompare(a, b) < 0 : a < b;
    },
    le(a, b) {
      return typeof a === 'string' && typeof b === 'string' ? cpCompare(a, b) <= 0 : a <= b;
    },
    gt(a, b) {
      return typeof a === 'string' && typeof b === 'string' ? cpCompare(a, b) > 0 : a > b;
    },
    ge(a, b) {
      return typeof a === 'string' && typeof b === 'string' ? cpCompare(a, b) >= 0 : a >= b;
    },
    cmp(a, b) {
      const kind = (x) => (typeof x === 'number' || typeof x === 'string' || Array.isArray(x) ? (Array.isArray(x) ? 'array' : typeof x) : null);
      if (kind(a) === null || kind(a) !== kind(b)) return a === b ? 0 : null;
      return rbCmp(a, b);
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
      if (!fn) return rbIter(col).slice();
      return rbIter(col).map((v) => fn(v));
    },
    flat_map(col, fn) {
      const out = [];
      for (const v of rbIter(col)) {
        const r = fn(v);
        if (Array.isArray(r)) out.push(...r);
        else out.push(r);
      }
      return out;
    },
    // list.each { |x| ... }: runs the block for each, and gives the list itself
    each(col, fn) {
      for (const v of rbIter(col)) fn(v);
      return col;
    },
    // each_with_index { |x, i| ... } gives the list itself, as in Ruby. Without a block it gives the [x, i] pairs,
    // so each_with_index.map { |x, i| ... } builds a list
    each_with_index(col, fn) {
      const items = rbIter(col);
      if (!fn) return items.map((v, i) => [v, i]);
      items.forEach((v, i) => fn(v, i));
      return col;
    },
    // list.map.with_index(offset) { |x, i| ... } and the same after each, select, reject and flat_map
    with_index(kind, col, offset, fn) {
      const items = rbIter(col);
      const o = Number(offset) || 0;
      if (!fn) return items.map((v, i) => [v, i + o]);
      if (kind === 'map' || kind === 'collect') return items.map((v, i) => fn(v, i + o));
      if (kind === 'flat_map') return [].concat(...items.map((v, i) => fn(v, i + o)));
      if (kind === 'select' || kind === 'filter') return items.filter((v, i) => isTruthy(fn(v, i + o)));
      if (kind === 'reject') return items.filter((v, i) => !isTruthy(fn(v, i + o)));
      items.forEach((v, i) => fn(v, i + o));
      return col;
    },
    // What a block with two or more parameters gets: one array yielded to it is spread over them
    yargs(y) {
      return y.length === 1 && Array.isArray(y[0]) ? y[0] : y;
    },
    // What a loop (each, for ... in) goes through: an array's elements, a hash's [key, value] pairs
    iter(col) {
      return rbIter(col);
    },
    each_with_object(col, memo, fn) {
      for (const v of rbIter(col)) fn(v, memo);
      return memo;
    },
    // inject / reduce: (init) { |acc, x| }, { |acc, x| }, (:+), (init, :+)
    inject(col, ...args) {
      let fn = typeof args[args.length - 1] === 'function' ? args.pop() : null;
      if (!fn) {
        const op = toStr(args.pop());
        fn = (a, b) => {
          if (op === '+') return rb.plus(a, b);
          if (op === '-') return a - b;
          if (op === '*') return a * b;
          if (op === '/') return a / b;
          if (op === 'max') return rbCmp(b, a) > 0 ? b : a;
          if (op === 'min') return rbCmp(b, a) < 0 ? b : a;
          throw rbError('NoMethodError', "undefined method '" + op + "' in inject", TypeError);
        };
      }
      const items = rbIter(col);
      let i = 0;
      let acc;
      if (args.length) acc = args[0];
      else {
        if (!items.length) return null;
        acc = items[0];
        i = 1;
      }
      for (; i < items.length; i++) acc = fn(acc, items[i]);
      return acc;
    },
    select(col, fn) {
      if (Array.isArray(col)) return col.filter((v) => isTruthy(fn(v)));
      if (isHash(col)) return hashFilter(col, (k, v) => isTruthy(fn(k, v)));
      return [];
    },
    reject(col, fn) {
      if (Array.isArray(col)) return col.filter((v) => !isTruthy(fn(v)));
      if (isHash(col)) return hashFilter(col, (k, v) => !isTruthy(fn(k, v)));
      return [];
    },
    partition(col, fn) {
      const yes = [];
      const no = [];
      for (const v of rbIter(col)) (isTruthy(fn(v)) ? yes : no).push(v);
      return [yes, no];
    },
    find(col, fn) {
      if (col === null || col === undefined) return null;
      const hit = rbIter(col).find((v) => isTruthy(fn(v)));
      return hit === undefined ? null : hit;
    },
    any(col, fn) {
      if (col === null || col === undefined) return false;
      const items = rbIter(col);
      return fn ? items.some((v) => isTruthy(fn(v))) : items.some(isTruthy);
    },
    all(col, fn) {
      if (col === null || col === undefined) return true;
      const items = rbIter(col);
      return fn ? items.every((v) => isTruthy(fn(v))) : items.every(isTruthy);
    },
    none(col, fn) {
      return !rb.any(col, fn);
    },
    count(col, fn) {
      if (typeof col === 'string') return codePoints(col).length;
      if (col === null || col === undefined || typeof col !== 'object') return 0;
      const items = rbIter(col);
      if (typeof fn === 'function') return items.filter((v) => isTruthy(fn(v))).length;
      if (fn !== undefined) return items.filter((v) => rbEqual(v, fn)).length;
      return items.length;
    },
    // Ruby's sum: integers add up exactly, and from the first float on it compensates for rounding
    // (Kahan-Babuska), so [0.1, 0.2, 0.3].sum is 0.6. sum("") and sum([]) join strings and lists.
    sum(col, init, fn) {
      if (typeof init === 'function') {
        fn = init;
        init = 0;
      }
      if (init === undefined || init === null) init = 0;
      if (col === null || col === undefined) return init;
      const xs = rbIter(col).map((v) => (fn ? fn(v) : v));
      if (typeof init !== 'number') return xs.reduce((a, b) => rb.plus(a, b), init);
      let k = 0;
      let acc = init;
      // Integers add up exactly while they stay below 2**53; past that (or from the first fraction) a number is
      // summed as a Float
      while (k < xs.length && Number.isSafeInteger(acc) && Number.isSafeInteger(xs[k]) && Number.isSafeInteger(acc + xs[k])) acc += xs[k++];
      let f = acc;
      let c = 0;
      for (; k < xs.length; k++) {
        const x = typeof xs[k] === 'number' ? xs[k] : Number(xs[k]) || 0;
        if (Number.isNaN(f)) continue;
        if (Number.isNaN(x)) {
          f = x;
          continue;
        }
        if (!Number.isFinite(x)) {
          f = !Number.isFinite(f) && Math.sign(x) !== Math.sign(f) ? NaN : x;
          continue;
        }
        if (!Number.isFinite(f)) continue;
        const t = f + x;
        if (Math.abs(f) >= Math.abs(x)) c += f - t + x;
        else c += x - t + f;
        f = t;
      }
      return f + c;
    },
    min(col) {
      if (!Array.isArray(col) || col.length === 0) return null;
      return col.reduce((a, b) => (rbCmp(b, a) < 0 ? b : a));
    },
    max(col) {
      if (!Array.isArray(col) || col.length === 0) return null;
      return col.reduce((a, b) => (rbCmp(b, a) > 0 ? b : a));
    },
    min_by(col, fn) {
      const items = rbIter(col);
      if (!items.length) return null;
      let best = items[0];
      let key = fn(best);
      for (let i = 1; i < items.length; i++) {
        const k = fn(items[i]);
        if (rbCmp(k, key) < 0) {
          best = items[i];
          key = k;
        }
      }
      return best;
    },
    max_by(col, fn) {
      const items = rbIter(col);
      if (!items.length) return null;
      let best = items[0];
      let key = fn(best);
      for (let i = 1; i < items.length; i++) {
        const k = fn(items[i]);
        if (rbCmp(k, key) > 0) {
          best = items[i];
          key = k;
        }
      }
      return best;
    },
    uniq(col, fn) {
      if (!Array.isArray(col)) return [];
      // Strings and numbers by value; arrays and hashes by their contents, as Ruby's eql? compares them
      const seen = new Set();
      const seenObjects = [];
      const out = [];
      for (let i = 0; i < col.length; i++) {
        const key = fn ? fn(col[i]) : col[i];
        if (key !== null && typeof key === 'object') {
          if (seenObjects.some((k) => rbEqual(k, key))) continue;
          seenObjects.push(key);
        } else {
          if (seen.has(key)) continue;
          seen.add(key);
        }
        out.push(col[i]);
      }
      return out;
    },
    compact(col) {
      if (Array.isArray(col)) return col.filter((v) => v !== null && v !== undefined);
      if (isHash(col)) return hashFilter(col, (k, v) => v !== null && v !== undefined);
      return col;
    },
    flatten(col, depth) {
      return Array.isArray(col) ? col.flat(depth === undefined ? Infinity : depth) : [];
    },
    sort(col, fn) {
      if (!Array.isArray(col)) return [];
      return col.slice().sort(fn ? (a, b) => fn(a, b) : rbCmp);
    },
    sort_by(col, fn) {
      const items = col === null || col === undefined ? [] : rbIter(col);
      const keyed = items.map((v) => [fn(v), v]);
      keyed.sort((a, b) => rbCmp(a[0], b[0]));
      return keyed.map((p) => p[1]);
    },
    group_by(col, fn) {
      const out = {};
      if (col === null || col === undefined) return out;
      for (const v of rbIter(col)) {
        const k = String(fn(v));
        if (hasOwn(out, k)) out[k].push(v);
        else hashSet(out, k, [v]);
      }
      return out;
    },
    zip(a, ...others) {
      return (Array.isArray(a) ? a : []).map((x, i) => [x, ...others.map((o) => (Array.isArray(o) && i < o.length ? o[i] : null))]);
    },
    first(col, n) {
      if (!Array.isArray(col)) return null;
      if (n !== undefined) return col.slice(0, n);
      return col.length > 0 ? col[0] : null;
    },
    last(col, n) {
      if (!Array.isArray(col)) return null;
      if (n !== undefined) return n === 0 ? [] : col.slice(-n);
      return col.length > 0 ? col[col.length - 1] : null;
    },
    take(col, n) {
      return Array.isArray(col) ? col.slice(0, n) : [];
    },
    drop(col, n) {
      return Array.isArray(col) ? col.slice(n) : [];
    },
    concat(a, b) {
      if (typeof a === 'string') return rb.push(a, b);
      if (!Array.isArray(a)) return noMethod(a, 'concat');
      return Array.isArray(b) ? a.concat(b) : noConversion(b, 'Array');
    },
    keys(h) {
      return isHash(h) ? hashKeys(h) : [];
    },
    values(h) {
      return isHash(h) ? hashKeys(h).map((k) => h[k]) : [];
    },
    // a's keys in their order, b's value for those b has too, then b's other keys in theirs
    merge(a, b) {
      if (!isHash(a)) return noMethod(a, 'merge', Array.isArray(a) ? 'lists join with a + b' : '');
      return isHash(b) ? rb.hash(a, b) : noConversion(b, 'Hash');
    },
    // A hash literal JS would reorder ({"b" => 1, "10" => 2}), or one with computed keys or **splats: each part is
    // [[key, value], ...] or a hash to splat, in order. A key given again keeps its first place and takes the new value.
    hash(...parts) {
      const out = {};
      for (const part of parts) {
        if (Array.isArray(part)) {
          for (const [k, v] of part) hashSet(out, k, v);
        } else if (isHash(part)) {
          for (const k of hashKeys(part)) hashSet(out, k, part[k]);
        }
      }
      return out;
    },
    // h.delete(key) / list.delete(value): changes it in place, and gives what it removed (nil when nothing)
    delete(col, key) {
      if (Array.isArray(col)) {
        let hit = null;
        for (let i = col.length - 1; i >= 0; i--) {
          if (rbEqual(col[i], key)) {
            hit = col[i];
            col.splice(i, 1);
          }
        }
        return hit;
      }
      if (isHash(col) && !isPlainHash(col) && typeof col.delete === 'function') return col.delete(key); // a Set, URLSearchParams
      if (isHash(col) && hasOwn(col, key)) {
        const v = col[key];
        hashDelete(col, key);
        return v;
      }
      return null;
    },
    eq(a, b) {
      return rbEqual(a, b);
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
    // "a" * 3 repeats a string, [0] * 3 a list, [1, 2] * "," joins; numbers multiply
    mul(a, b) {
      if (typeof a === 'string') {
        if (typeof b !== 'number' || b < 0) throw rbError('TypeError', 'no implicit conversion into Integer', TypeError);
        return a.repeat(Math.trunc(b));
      }
      if (Array.isArray(a)) {
        if (typeof b === 'string') return rb.join(a, b);
        const out = [];
        for (let i = 0; i < Math.trunc(b); i++) out.push(...a);
        return out;
      }
      return a * b;
    },
    // A copy one level deep: changing the copy leaves the original as it was
    dup(v) {
      if (Array.isArray(v)) return v.slice();
      if (isPlainHash(v)) return rb.hash(v);
      return v;
    },
    bytesize(s) {
      return new TextEncoder().encode(toStr(s)).length;
    },
    // Integer("12") is 12; Integer("12x"), Integer(nil) and Integer("") raise, as in Ruby
    int_cast(v, opts) {
      const fail = () => {
        if (opts && opts.exception === false) return null;
        if (v === null || v === undefined) throw rbError('TypeError', "can't convert nil into Integer", TypeError);
        throw rbError('ArgumentError', 'invalid value for Integer(): ' + rbInspect(v));
      };
      if (typeof v === 'number') return Number.isFinite(v) ? Math.trunc(v) || 0 : fail();
      if (typeof v !== 'string') return fail();
      const m = /^[\t\n\v\f\r ]*([+-]?)(0[xX][0-9a-fA-F]+(?:_[0-9a-fA-F]+)*|0[bB][01]+(?:_[01]+)*|0[oO]?[0-7]+(?:_[0-7]+)*|\d+(?:_\d+)*)[\t\n\v\f\r ]*$/.exec(v);
      if (!m) return fail();
      let digits = m[2].replace(/_/g, '');
      let n;
      if (/^0[xX]/.test(digits)) n = parseInt(digits.slice(2), 16);
      else if (/^0[bB]/.test(digits)) n = parseInt(digits.slice(2), 2);
      else if (/^0[oO]/.test(digits)) n = parseInt(digits.slice(2), 8);
      else if (/^0\d/.test(digits)) n = parseInt(digits.slice(1), 8);
      else n = Number(digits);
      return m[1] === '-' ? -n || 0 : n;
    },
    // Float("1.5") is 1.5; Float("abc") and Float(nil) raise
    float_cast(v, opts) {
      const fail = () => {
        if (opts && opts.exception === false) return null;
        if (v === null || v === undefined) throw rbError('TypeError', "can't convert nil into Float", TypeError);
        throw rbError('ArgumentError', 'invalid value for Float(): ' + rbInspect(v));
      };
      if (typeof v === 'number') return v;
      if (typeof v !== 'string') return fail();
      const m = /^[\t\n\v\f\r ]*([+-]?(?:\d+(?:_\d+)*(?:\.\d+(?:_\d+)*)?|\.\d+)(?:[eE][+-]?\d+)?)[\t\n\v\f\r ]*$/.exec(v);
      if (!m) return fail();
      return Number(m[1].replace(/_/g, ''));
    },
    // The values a multiple assignment takes apart: a list as it is, nil as [nil], anything else as [it]
    to_ary(v) {
      return Array.isArray(v) ? v : [v === undefined ? null : v];
    },
    filter_map(col, fn) {
      const out = [];
      for (const v of rbIter(col)) {
        const r = fn(v);
        if (isTruthy(r)) out.push(r);
      }
      return out;
    },
    tally(col) {
      const out = {};
      for (const v of rbIter(col)) {
        const k = String(v);
        hashSet(out, k, hasOwn(out, k) ? out[k] + 1 : 1);
      }
      return out;
    },
    find_index(col, fn) {
      const items = rbIter(col);
      const i = typeof fn === 'function' ? items.findIndex((v) => isTruthy(fn(v))) : items.findIndex((v) => rbEqual(v, fn));
      return i === -1 ? null : i;
    },
    take_while(col, fn) {
      const out = [];
      for (const v of rbIter(col)) {
        if (!isTruthy(fn(v))) break;
        out.push(v);
      }
      return out;
    },
    drop_while(col, fn) {
      const items = rbIter(col);
      let i = 0;
      while (i < items.length && isTruthy(fn(items[i]))) i++;
      return items.slice(i);
    },
    each_slice(col, n, fn) {
      const items = rbIter(col);
      const out = [];
      for (let i = 0; i < items.length; i += n) out.push(items.slice(i, i + n));
      if (!fn) return out;
      out.forEach((slice) => fn(slice));
      return col;
    },
    // 3.times / 1.upto(3) / 3.downto(1) with a block in an expression (as a statement they are loops)
    times(n, fn) {
      const items = rb.range(0, n, true);
      if (!fn) return items;
      items.forEach((i) => fn(i));
      return n;
    },
    upto(a, b, fn) {
      const items = rb.range(a, b, false);
      if (!fn) return items;
      items.forEach((i) => fn(i));
      return a;
    },
    downto(a, b, fn) {
      const items = rb.range(b, a, false).reverse();
      if (!fn) return items;
      items.forEach((i) => fn(i));
      return a;
    },
    range(a, b, exclusive) {
      if (b === null || b === undefined) throw rbError('RangeError', 'cannot convert endless range to an array', RangeError);
      const out = [];
      const end = exclusive ? b - 1 : b;
      for (let i = a; i <= end; i++) out.push(i);
      return out;
    },
    // Ruby's format / sprintf / "..." % args: flags (- + space 0 #), width, precision, %<name>s and %{name}.
    // Numbers round as Ruby's do: "%.2f" % 2.675 is "2.68", "%.0f" % 0.5 is "0", "%.2f" % -0.0 is "-0.00".
    format(fmt, ...args) {
      const f = toStr(fmt);
      const hash = args.length === 1 && isPlainHash(args[0]) ? args[0] : null;
      let argi = 0;
      const next = () => {
        if (argi >= args.length) throw rbError('ArgumentError', 'too few arguments');
        return args[argi++];
      };
      const named = (name) => {
        if (!hash) throw rbError('ArgumentError', 'one hash required');
        if (!hasOwn(hash, name)) throw rbError('KeyError', 'key<' + name + '> not found');
        return hash[name];
      };
      let out = '';
      let i = 0;
      while (i < f.length) {
        const c = f[i];
        if (c !== '%') {
          out += c;
          i++;
          continue;
        }
        i++;
        if (f[i] === '%') {
          out += '%';
          i++;
          continue;
        }
        let flags = '';
        let width = null;
        let prec = null;
        let val;
        let has = false;
        let template = false;
        for (;;) {
          const ch = f[i];
          if (ch === '-' || ch === '+' || ch === ' ' || ch === '0' || ch === '#') {
            flags += ch;
            i++;
          } else if (ch === '<' || ch === '{') {
            const close = f.indexOf(ch === '<' ? '>' : '}', i);
            if (close < 0) throw rbError('ArgumentError', 'malformed name - unmatched parenthesis');
            val = named(f.slice(i + 1, close));
            has = true;
            template = ch === '{';
            i = close + 1;
            if (template) break;
          } else if (ch === '*') {
            width = Number(next());
            if (width < 0) {
              flags += '-';
              width = -width;
            }
            i++;
          } else if (ch >= '1' && ch <= '9' && width === null) {
            let w = '';
            while (f[i] >= '0' && f[i] <= '9') w += f[i++];
            width = Number(w);
          } else if (ch === '.') {
            i++;
            let p = '';
            if (f[i] === '*') {
              p = String(next());
              i++;
            } else {
              while (f[i] >= '0' && f[i] <= '9') p += f[i++];
            }
            prec = Number(p || 0);
          } else {
            break;
          }
        }
        if (template) {
          out += convert('s', val, flags, width, prec);
          continue;
        }
        const type = f[i++];
        if (!has) val = next();
        out += convert(type, val, flags, width, prec);
      }
      return out;
    },
    z_index(layer, offset) {
      const base = { base: 0, dropdown: 1000, sticky: 1100, overlay: 1200, modal: 1300, popover: 1400, toast: 1500, tooltip: 1600 };
      const b = base[String(layer || 'base')] ?? 0;
      return b + (Number(offset) || 0);
    },
    z_index_next(layer) {
      const store = zStore();
      const key = String(layer || 'modal');
      const cur = store[key] !== undefined ? store[key] : rb.z_index(key, 0);
      const next = cur + 1;
      store[key] = next;
      return next;
    },
    z_index_release(layer, val) {
      const store = zStore();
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
