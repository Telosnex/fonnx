// The query of this Worker URL holds the fonnx webVersion (kiln
// ADR 002 D7). ORT and its Wasm files load with the same query, so a browser
// does not use a cached file of another version.
const query = new URL(import.meta.url).search;
// Messages that arrive while ORT loads have no handler yet. Keep them, and
// dispatch them again at the end of this module.
const earlyMessages = [];
self.onmessage = ({ data }) => earlyMessages.push(data);
const ort = await import(`./ort.min.mjs${query}`);

// Half the cores, as for NemoAsr.
const cores = navigator.hardwareConcurrency || 1;
ort.env.wasm.numThreads = Math.max(1, Math.floor(cores / 2));
ort.env.wasm.wasmPaths = {
  mjs: new URL(`./ort-wasm-simd-threaded.mjs${query}`, import.meta.url).href,
  wasm: new URL(`./ort-wasm-simd-threaded.wasm${query}`, import.meta.url).href,
};

const selfPrefix = 'cache.self_attention_cache.';
const crossPrefix = 'cache.cross_attention_cache.';

const engines = new Map();

// A cache name without its leading `input.` or `output.`.
function bare(name) {
  for (const prefix of ['input.', 'output.']) {
    if (name.startsWith(prefix)) return name.slice(prefix.length);
  }
  return name;
}

function disposeTensor(tensor) {
  if (tensor && typeof tensor.dispose === 'function') tensor.dispose();
}

function releaseState(engine) {
  disposeTensor(engine.encoderMask);
  engine.encoderMask = null;
  for (const tensor of engine.cross.values()) disposeTensor(tensor);
  for (const tensor of engine.self.values()) disposeTensor(tensor);
  engine.cross.clear();
  engine.self.clear();
}

async function releaseEngine(engine) {
  releaseState(engine);
  for (const session of Object.values(engine.sessions)) await session.release();
}

// The graph interfaces of model_io.json that decoding needs; see
// _ModelIo in cohere_transcribe_ort_backend.dart.
function parseIo(io) {
  const cacheInitOutputs = io.cache_init.outputs.map((t) => t.name);
  const decoderCacheInputs = [];
  const selfInputs = [];
  for (const t of io.decoder.inputs) {
    const b = bare(t.name);
    if (!b.startsWith('cache.')) continue;
    decoderCacheInputs.push(t.name);
    if (b.startsWith(selfPrefix)) {
      // [1, heads, length, head_dim]; the length starts at 0.
      const shape = t.shape.map((d) => (typeof d === 'number' ? d : Number.parseInt(d, 10) || 0));
      shape[2] = 0;
      selfInputs.push({ name: t.name, shape });
    } else if (!b.startsWith(crossPrefix)) {
      throw new Error(`Unknown decoder cache input ${t.name}`);
    }
  }
  const decoderOutputs = io.decoder.outputs.map((t) => t.name);
  if (decoderOutputs[0] !== 'logits') throw new Error('The first decoder output must be logits');
  return { cacheInitOutputs, decoderCacheInputs, selfInputs, decoderOutputs };
}

async function createEngine({ io, graphs }) {
  const engine = {
    io: parseIo(io),
    sessions: {},
    encoderMask: null,
    cross: new Map(),
    self: new Map(),
  };
  try {
    for (const { name, model, data, dataPath } of graphs) {
      // dataPath is the name that the graph gives its weights.
      engine.sessions[name] = await ort.InferenceSession.create(model, {
        executionProviders: ['wasm'],
        externalData: [{ path: dataPath, data: new Uint8Array(data) }],
      });
    }
    for (const name of ['encoder', 'cache_init', 'decoder']) {
      if (!engine.sessions[name]) throw new Error(`No ${name} graph`);
    }
    return engine;
  } catch (error) {
    await releaseEngine(engine);
    throw error;
  }
}

function requireEngine(engineId) {
  const engine = engines.get(engineId);
  if (!engine) throw new Error(`Unknown Cohere Transcribe engine: ${engineId}`);
  return engine;
}

async function encode(engine, features, frames, validFrames) {
  releaseState(engine);
  const bins = features.length / frames;
  const mask = new Uint8Array(frames);
  mask.fill(1, 0, validFrames);
  const inputs = {
    input_features: new ort.Tensor('float32', features, [1, frames, bins]),
    'input.attention_mask': new ort.Tensor('bool', mask, [1, frames]),
  };
  let encoded;
  try {
    encoded = await engine.sessions.encoder.run(inputs, ['last_hidden_state', 'output.attention_mask']);
  } finally {
    for (const tensor of Object.values(inputs)) disposeTensor(tensor);
  }
  try {
    const caches = await engine.sessions.cache_init.run(
      {
        'encoder_outputs.last_hidden_state': encoded.last_hidden_state,
        'encoder_outputs.attention_mask': encoded['output.attention_mask'],
      },
      engine.io.cacheInitOutputs,
    );
    for (const name of engine.io.cacheInitOutputs) engine.cross.set(bare(name), caches[name]);
  } catch (error) {
    disposeTensor(encoded['output.attention_mask']);
    throw error;
  } finally {
    disposeTensor(encoded.last_hidden_state);
  }
  // The decoder reads the encoder mask.
  engine.encoderMask = encoded['output.attention_mask'];
  for (const { name, shape } of engine.io.selfInputs) {
    engine.self.set(bare(name), new ort.Tensor('float32', new Float32Array(0), shape));
  }
}

async function decode(engine, token) {
  if (!engine.encoderMask) throw new Error('Call encode first');
  const ids = new ort.Tensor('int64', BigInt64Array.of(BigInt(token)), [1, 1]);
  const feeds = { decoder_input_ids: ids, 'encoder_outputs.attention_mask': engine.encoderMask };
  for (const name of engine.io.decoderCacheInputs) {
    const b = bare(name);
    const value = engine.self.get(b) ?? engine.cross.get(b);
    if (!value) throw new Error(`No value for decoder input ${name}`);
    feeds[name] = value;
  }
  let outputs;
  try {
    outputs = await engine.sessions.decoder.run(feeds, engine.io.decoderOutputs);
  } finally {
    disposeTensor(ids);
  }
  const logits = outputs.logits.data.slice();
  disposeTensor(outputs.logits);
  for (const name of engine.io.decoderOutputs.slice(1)) {
    const b = bare(name);
    disposeTensor(engine.self.get(b));
    engine.self.set(b, outputs[name]);
  }
  return logits;
}

// For the browser test of the ?v= query on every loaded file. This listener
// is added before onmessage, so its reply comes first.
self.addEventListener('message', ({ data }) => {
  if (data?.action !== 'resourceUrls') return;
  self.postMessage({
    messageId: data.messageId,
    action: 'resourceUrls',
    urls: performance.getEntriesByType('resource').map((e) => e.name),
  });
});

self.onmessage = async ({ data }) => {
  const { action, messageId, engineId } = data;
  try {
    if (data.protocolVersion !== 1) throw new Error('Unsupported FONNX Worker protocol');
    if (action === 'resourceUrls') return;
    if (action === 'load') {
      const engine = await createEngine(data);
      const previous = engines.get(engineId);
      if (previous) await releaseEngine(previous);
      engines.set(engineId, engine);
      self.postMessage({ action: 'result', messageId });
      return;
    }
    const engine = requireEngine(engineId);
    if (action === 'encode') {
      await encode(engine, data.features, data.frames, data.validFrames);
      self.postMessage({ action: 'result', messageId });
    } else if (action === 'decode') {
      const result = await decode(engine, data.token);
      self.postMessage({ action: 'result', messageId, result }, [result.buffer]);
    } else if (action === 'close') {
      await releaseEngine(engine);
      engines.delete(engineId);
      self.postMessage({ action: 'result', messageId });
    } else {
      throw new Error(`Unknown action: ${action}`);
    }
  } catch (error) {
    self.postMessage({ action: 'error', messageId, error: `${error.message}\n${error.stack || ''}` });
  }
};

for (const data of earlyMessages.splice(0)) {
  self.dispatchEvent(new MessageEvent('message', { data }));
}
