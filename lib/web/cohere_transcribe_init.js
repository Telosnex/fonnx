// The query of this module URL holds the fonnx webVersion (kiln
// ADR 002 D7). Each file that it loads gets the same query.
const query = new URL(import.meta.url).search;
const { FonnxWorkerRpc, fetchModel } = await import(`./fonnx_worker_rpc.js${query}`);

const rpc = new FonnxWorkerRpc(
  new URL(`./cohere_transcribe_worker.js${query}`, import.meta.url),
  'cohere_transcribe',
);

const graphNames = ['encoder', 'cache_init', 'decoder'];

// directory holds model_io.json and, for each graph, model.onnx and the
// weights it names, model.onnx.data.
window.fonnxCohereTranscribeLoad = async (engineId, directory) => {
  const label = 'Cohere Transcribe';
  const ioResponse = await fetch(`${directory}/model_io.json`);
  if (!ioResponse.ok) {
    throw new Error(`Unable to fetch ${label} ${directory}/model_io.json: HTTP ${ioResponse.status}`);
  }
  const io = await ioResponse.json();
  const graphs = await Promise.all(
    graphNames.map(async (name) => {
      const [model, data] = await Promise.all([
        fetchModel(`${directory}/${name}/model.onnx`, label),
        fetchModel(`${directory}/${name}/model.onnx.data`, label),
      ]);
      return { name, model, data };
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
