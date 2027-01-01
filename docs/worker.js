// Runs bpng.wasm off the page's thread. Every picture gets a fresh instance, so memory never piles up.
let compiled;
onmessage = async ({ data: { id, bytes, mode, value, level } }) => {
  try {
    compiled ??= fetch('bpng.wasm').then(r => { if (!r.ok) throw Error('bpng.wasm: HTTP ' + r.status); return r.arrayBuffer(); }).then(b => WebAssembly.compile(b));
    const w = (await WebAssembly.instantiate(await compiled, {})).exports;
    const view = (p, n) => new Uint8Array(w.memory.buffer, p, n);
    const p = w.alloc(bytes.length);
    if (!p) throw Error('OutOfMemory');
    view(p, bytes.length).set(bytes);
    const start = performance.now();
    if (!w.optimize(p, bytes.length, mode, value, level)) throw Error(new TextDecoder().decode(view(w.errorPtr(), w.errorLen())));
    const ms = performance.now() - start, out = view(w.resultPtr(), w.resultLen()).slice();
    postMessage({ id, out, ms }, [out.buffer]);
  } catch (e) {
    if (String(e.message).startsWith('bpng.wasm')) compiled = undefined;
    postMessage({ id, error: e instanceof WebAssembly.RuntimeError ? 'OutOfMemory' : e.message });
  }
};
