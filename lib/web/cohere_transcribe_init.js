// The query of this module URL holds the fonnx webVersion (kiln
// ADR 002 D7). Each file that it loads gets the same query.
const query = new URL(import.meta.url).search;
const { FonnxWorkerRpc, fetchModel } = await import(`./fonnx_worker_rpc.js${query}`);

const rpc = new FonnxWorkerRpc(
  new URL(`./cohere_transcribe_worker.js${query}`, import.meta.url),
  'cohere_transcribe',
);

// request: modelIoUrl, and for each of encoder, cache_init and decoder, its
// name, modelUrl, dataUrl and dataPath, the name that the graph gives its
// weights.
window.fonnxCohereTranscribeLoad = async (engineId, request) => {
  const label = 'Cohere Transcribe';
  const ioResponse = await fetch(request.modelIoUrl);
  if (!ioResponse.ok) {
    throw new Error(`Unable to fetch ${label} ${request.modelIoUrl}: HTTP ${ioResponse.status}`);
  }
  const io = await ioResponse.json();
  const graphs = await Promise.all(
    Array.from(request.graphs, async ({ name, modelUrl, dataUrl, dataPath }) => {
      const [model, data] = await Promise.all([fetchModel(modelUrl, label), fetchModel(dataUrl, label)]);
      return { name, model, data, dataPath };
    }),
  );
  const transfer = graphs.flatMap((g) => [g.model, g.data]);
  await rpc.request('load', { engineId, io, graphs }, transfer);
};

window.fonnxCohereTranscribeEncode = (engineId, features, frames, validFrames) =>
  rpc.request('encode', { engineId, features, frames, validFrames });
window.fonnxCohereTranscribeDecode = async (engineId, token) =>
  (await rpc.request('decode', { engineId, token })).result;
window.fonnxCohereTranscribeClose = (engineId) => rpc.request('close', { engineId });
