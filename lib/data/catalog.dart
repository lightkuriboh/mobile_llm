class Artifact {
  final String name, sha;
  final int bytes;
  final String? url;
  final ({int bytes, String sha, int tokenTypeOffset, String preparedSha})?
  alternateImport;

  const Artifact(
    this.name,
    this.sha,
    this.bytes, [
    this.url,
    this.alternateImport,
  ]);

  bool acceptsImport(int size, String digest) =>
      (size == bytes && digest == sha) ||
      (alternateImport?.bytes == size && alternateImport?.sha == digest);
}

enum ModelFamily { gemma4, qwen3, qwen35 }

enum InferenceEngine {
  llamaCpp('llama.cpp'),
  liteRtLm('LiteRT-LM'),
  execuTorch('ExecuTorch');

  const InferenceEngine(this.label);
  final String label;
}

enum ModelFormat {
  gguf(InferenceEngine.llamaCpp),
  liteRtLm(InferenceEngine.liteRtLm),
  pte(InferenceEngine.execuTorch);

  const ModelFormat(this.engine);
  final InferenceEngine engine;
}

class ChatModel {
  final String id, label;
  final ModelFamily family;
  final ModelFormat format;
  final Artifact weights;
  final Artifact? projector, tokenizer;
  InferenceEngine get engine => format.engine;
  final bool embeddedVision, supportsMtp;

  bool get supportsLora => format == ModelFormat.gguf;

  bool? mtpRequest(bool requested) => supportsMtp ? requested : null;
  final String? edition;

  const ChatModel(
    this.id,
    this.label,
    this.weights, {
    required this.family,
    required this.format,
    this.projector,
    this.tokenizer,
    this.embeddedVision = false,
    this.supportsMtp = false,
    this.edition,
  });
}

const e2bQ2 = Artifact(
  'Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-Q2_K_P.gguf',
  'c9213a33b16d513482790bb7092243f783a450e35f7deca584a41e0470afdb97',
  3009448896,
  'https://huggingface.co/HauhauCS/Gemma-4-E2B-Uncensored-HauhauCS-Aggressive/resolve/da8593c3e407afcd3e7da94ff2d69d77e2a28a48/Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-Q2_K_P.gguf',
);
const e2bQ8 = Artifact(
  'Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-Q8_K_P.gguf',
  'dfee358c38cc41419dd538d9afe2e22245738c752a2e6b5adb9a6654cf30d67b',
  5036057536,
  'https://huggingface.co/HauhauCS/Gemma-4-E2B-Uncensored-HauhauCS-Aggressive/resolve/da8593c3e407afcd3e7da94ff2d69d77e2a28a48/Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-Q8_K_P.gguf',
);
const e2bVision = Artifact(
  'mmproj-Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-f16.gguf',
  '628b7e999f89beef70b32396ae84f59c096e867747d7901f0134064ff672e290',
  985570240,
  'https://huggingface.co/HauhauCS/Gemma-4-E2B-Uncensored-HauhauCS-Aggressive/resolve/da8593c3e407afcd3e7da94ff2d69d77e2a28a48/mmproj-Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-f16.gguf',
);
const e2bLite = Artifact(
  'gemma-4-E2B-it.litertlm',
  '181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c',
  2588147712,
  'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/2e12bfd869b2962984f97a1f2a26807316d534cc/gemma-4-E2B-it.litertlm',
);
const e4bQ2 = Artifact(
  'Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-Q2_K_P.gguf',
  '1292d4767733de9e182a9bfd274d371103f0695cc0ca1f5f6678e5a855942d42',
  4431882208,
  'https://huggingface.co/HauhauCS/Gemma-4-E4B-Uncensored-HauhauCS-Aggressive/resolve/45b6a334b4bcd1d7f37179df58b3b1d66a184e5d/Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-Q2_K_P.gguf',
);
const e4bQ8 = Artifact(
  'Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-Q8_K_P.gguf',
  'a4c4177f9fd7e3f56522675afb742f079a53f9226195b7db5e9888c872f053da',
  8133226464,
  'https://huggingface.co/HauhauCS/Gemma-4-E4B-Uncensored-HauhauCS-Aggressive/resolve/45b6a334b4bcd1d7f37179df58b3b1d66a184e5d/Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-Q8_K_P.gguf',
);
const e4bVision = Artifact(
  'mmproj-Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-f16.gguf',
  'debad39ab9c1152ab67695a674fb35e8375b2320c57bfd5075835d3ccb16c7db',
  990288832,
  'https://huggingface.co/HauhauCS/Gemma-4-E4B-Uncensored-HauhauCS-Aggressive/resolve/45b6a334b4bcd1d7f37179df58b3b1d66a184e5d/mmproj-Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-f16.gguf',
);
const e4bLite = Artifact(
  'gemma-4-E4B-it.litertlm',
  '0b2a8980ce155fd97673d8e820b4d29d9c7d99b8fa6806f425d969b145bd52e0',
  3659530240,
  'https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm/resolve/f254b5ba6e36f7d89cc7892e268e9877bc20f0a0/gemma-4-E4B-it.litertlm',
);
const _qwen35Source =
    'https://huggingface.co/HauhauCS/Qwen3.5-2B-Uncensored-HauhauCS-Aggressive/resolve/2bcf35c1ebf62c837c12c1aa90b578ff4717e831';
const qwen35Weights = Artifact(
  'Qwen3.5-2B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf',
  'be3ccca13a9d1bc8b67165ea80bd103cd6151a37ad131183cc7ca388f78d9517',
  1270808032,
  '$_qwen35Source/Qwen3.5-2B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf',
  // Same tensors with an earlier chat template and UINT32 token-type metadata.
  (
    bytes: 1270808000,
    sha: '55d6c24cbfcaed4bcf3343e276557ebcf6acd923310d67f75d3440caf977e941',
    tokenTypeOffset: 4854603,
    preparedSha:
        '9e692f11018fd56d67dbc8ec3ff8646e70f1dddca2151a7eb2988b9cd36fe382',
  ),
);
const qwen35Projector = Artifact(
  'mmproj-Qwen3.5-2B-Uncensored-HauhauCS-Aggressive-f16.gguf',
  'a86ac75fbd9a11d1883c688969d88a11d3d24a729cc7e181833fd2e1b3865c9d',
  668226688,
  '$_qwen35Source/mmproj-Qwen3.5-2B-Uncensored-HauhauCS-Aggressive-f16.gguf',
);
const qwen3Weights = Artifact(
  'Qwen3-0.6B-heretic-abliterated-uncensored.Q8_0.gguf',
  'a7d6bd3e00bbc2ab41f99bd436dc53b02e613b34855b4750d56370cbb1e8e558',
  639447584,
);

const qwen35 = ChatModel(
  'qwen35_2b_q4',
  'Qwen3.5 2B · Q4_K_M',
  qwen35Weights,
  family: ModelFamily.qwen35,
  format: ModelFormat.gguf,
  projector: qwen35Projector,
  edition: 'HauhauCS Aggressive',
);
const qwen3 = ChatModel(
  'qwen3_06b_q8',
  'Qwen3 0.6B · Q8_0',
  qwen3Weights,
  family: ModelFamily.qwen3,
  format: ModelFormat.gguf,
  edition: 'Heretic',
);

const _execuTorchArtifacts =
    'https://github.com/abdelaziz-mahdy/executorch_flutter_models/releases/download/v1.6.0';
const qwen3ExecuTorch = ChatModel(
  'qwen3_06b_executorch',
  'Qwen3 0.6B · XNNPACK',
  Artifact(
    'qwen3_0.6b_xnnpack.pte',
    '8d4f3113ec800accd35b72743c64a8de8343650f449dcd94a96c21ef838014b7',
    492501248,
    '$_execuTorchArtifacts/qwen3_0.6b_xnnpack.pte',
  ),
  family: ModelFamily.qwen3,
  format: ModelFormat.pte,
  tokenizer: Artifact(
    'qwen3_0.6b_tokenizer.json',
    'aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4',
    11422654,
    '$_execuTorchArtifacts/qwen3_0.6b_tokenizer.json',
  ),
);

const catalog = [
  ChatModel(
    'e2bQ2',
    'Gemma 4 E2B · Q2_K_P',
    e2bQ2,
    family: ModelFamily.gemma4,
    format: ModelFormat.gguf,
    projector: e2bVision,
    edition: 'HauhauCS Aggressive',
  ),
  ChatModel(
    'e2bQ8',
    'Gemma 4 E2B · Q8_K_P',
    e2bQ8,
    family: ModelFamily.gemma4,
    format: ModelFormat.gguf,
    projector: e2bVision,
    edition: 'HauhauCS Aggressive',
  ),
  ChatModel(
    'e2bLite',
    'Gemma 4 E2B-IT · LiteRT',
    e2bLite,
    family: ModelFamily.gemma4,
    format: ModelFormat.liteRtLm,
    embeddedVision: true,
    supportsMtp: true,
  ),
  ChatModel(
    'e4bQ2',
    'Gemma 4 E4B · Q2_K_P',
    e4bQ2,
    family: ModelFamily.gemma4,
    format: ModelFormat.gguf,
    projector: e4bVision,
    edition: 'HauhauCS Aggressive',
  ),
  ChatModel(
    'e4bQ8',
    'Gemma 4 E4B · Q8_K_P',
    e4bQ8,
    family: ModelFamily.gemma4,
    format: ModelFormat.gguf,
    projector: e4bVision,
    edition: 'HauhauCS Aggressive',
  ),
  ChatModel(
    'e4bLite',
    'Gemma 4 E4B-IT · LiteRT',
    e4bLite,
    family: ModelFamily.gemma4,
    format: ModelFormat.liteRtLm,
    embeddedVision: true,
    supportsMtp: true,
  ),
  qwen35,
  qwen3,
  qwen3ExecuTorch,
];
