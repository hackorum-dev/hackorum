(() => {
  const script = document.currentScript;
  const mode = script && script.dataset.hkMode;
  const reload = !(script && script.dataset.hkReload === "false");

  // runs inside the worker: only its own scope is available there
  function worker(scope) {
    const K = new Int32Array([
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
      0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
      0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
      0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
      0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
      0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]);
    const W = new Int32Array(64);
    const ror = (x, n) => (x >>> n) | (x << (32 - n));

    function sha256(bytes) {
      const len = bytes.length;
      const buf = new Uint8Array(((len + 72) >> 6) << 6);
      buf.set(bytes);
      buf[len] = 0x80;
      const bits = len * 8;
      buf[buf.length - 4] = bits >>> 24;
      buf[buf.length - 3] = bits >>> 16;
      buf[buf.length - 2] = bits >>> 8;
      buf[buf.length - 1] = bits;

      const H = new Int32Array([
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
      ]);
      for (let off = 0; off < buf.length; off += 64) {
        for (let i = 0; i < 16; i++) {
          const j = off + i * 4;
          W[i] = (buf[j] << 24) | (buf[j + 1] << 16) | (buf[j + 2] << 8) | buf[j + 3];
        }
        for (let i = 16; i < 64; i++) {
          const x = W[i - 15];
          const y = W[i - 2];
          const s0 = ror(x, 7) ^ ror(x, 18) ^ (x >>> 3);
          const s1 = ror(y, 17) ^ ror(y, 19) ^ (y >>> 10);
          W[i] = (W[i - 16] + s0 + W[i - 7] + s1) | 0;
        }

        let a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
        for (let i = 0; i < 64; i++) {
          const t1 = (h + (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + W[i]) | 0;
          const t2 = ((ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) + ((a & b) ^ (a & c) ^ (b & c))) | 0;
          h = g; g = f; f = e; e = (d + t1) | 0;
          d = c; c = b; b = a; a = (t1 + t2) | 0;
        }
        H[0] += a; H[1] += b; H[2] += c; H[3] += d;
        H[4] += e; H[5] += f; H[6] += g; H[7] += h;
      }
      return H;
    }

    function zeroBits(H) {
      let n = 0;
      for (let i = 0; i < 8; i++) {
        const z = Math.clz32(H[i]);
        n += z;
        if (z < 32) break;
      }
      return n;
    }

    function solve(challenge, bits) {
      const prefix = new TextEncoder().encode(challenge + ".");
      for (let nonce = 0; nonce < 1e12; nonce++) {
        const digits = String(nonce);
        const bytes = new Uint8Array(prefix.length + digits.length);
        bytes.set(prefix);
        for (let i = 0; i < digits.length; i++) bytes[prefix.length + i] = digits.charCodeAt(i);
        if (zeroBits(sha256(bytes)) >= bits) return digits;
      }
      return null;
    }

    scope.onmessage = (e) => scope.postMessage(solve(e.data.challenge, e.data.bits));
    return { sha256, solve };
  }

  function solveInWorker(challenge, bits) {
    return new Promise((resolve) => {
      const url = URL.createObjectURL(new Blob([`(${worker})(self)`], { type: "text/javascript" }));
      const w = new Worker(url);
      const finish = (nonce) => {
        clearTimeout(timer);
        w.terminate();
        URL.revokeObjectURL(url);
        resolve(nonce);
      };
      const timer = setTimeout(() => finish(null), 10000);
      w.onmessage = (e) => finish(e.data);
      w.onerror = () => finish(null);
      w.postMessage({ challenge, bits });
    });
  }

  async function check() {
    const res = await fetch("/hk/challenge", { credentials: "same-origin", cache: "no-store" });
    if (!res.ok) return false;
    const { challenge, bits } = await res.json();
    const nonce = await solveInWorker(challenge, bits);
    if (nonce == null) return false;
    const verify = await fetch("/hk/verify", {
      method: "POST",
      credentials: "same-origin",
      body: new URLSearchParams({ challenge, nonce })
    });
    return verify.status === 204;
  }

  function run() {
    if (!window.__hkCheck) window.__hkCheck = check().catch(() => false);
    return window.__hkCheck;
  }

  function takeReload() {
    try {
      const count = Number(sessionStorage.getItem("hk-reloads")) || 0;
      if (count >= 5) return false;
      sessionStorage.setItem("hk-reloads", String(count + 1));
      return true;
    } catch (e) {
      return false;
    }
  }

  if (mode === "page") {
    run();
  } else if (mode === "check") {
    const status = document.getElementById("hk-status");
    const original = status && status.innerHTML;
    if (status) status.textContent = "Checking your browser...";
    run().then((ok) => {
      if (!ok) {
        if (status) status.innerHTML = original;
      } else if (!reload) {
        if (status) status.textContent = "Checked. Please submit again.";
      } else if (takeReload()) {
        location.reload();
      } else if (status) {
        status.textContent = "Checked. Please reload the page.";
      }
    });
  } else if (mode === "wait") {
    if (reload && takeReload()) setTimeout(() => location.reload(), 4000 + Math.random() * 3000);
  }
})();
