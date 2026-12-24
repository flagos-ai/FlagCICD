# FlagOS Shared Tests

Shared, centrally-maintained test cases for the FlagOS weekly pipeline — distinct from [`flagos-user-tests/`](../flagos-user-tests/), which holds user-perspective (self-contained setup/run/verify) cases contributed by end users.

## Design principle: path for identity, metadata for selection

The directory path encodes only the **two stable dimensions** that answer *"what is this test about?"*:

```
tests/<scenario>/<model>/<case>.yaml
tests/<scenario>/<model>/gold_values/<case>.json
```

Every other dimension is **orthogonal** — a test is *inference* **and** *accuracy* **and** *vLLM* **and** *CUDA* **and** *P0* all at once. These do **not** go into the path; they live in the case's `meta:` block and are filtered by the CI selector:

| Field (`meta.*`) | Values | Purpose |
|------------------|--------|---------|
| `stage` | `train` / `inference` / `rl` | 训练 / 推理 / 强化学习 |
| `type` | `accuracy` / `performance` / `correctness` | 准确率 / 性能 / 正确性 |
| `framework` | `vllm` / `sglang` / `flagscale` / … | inference/train backend |
| `priority` | `P0` / `P1` / `P2` | weekly must-run → biweekly |
| `resources.platform` | `cuda` / `rocm` / `ascend-npu` / `xpu` / `cpu` | hardware target |

### Why not put stage/type in the path?

Encoding orthogonal dimensions as directory levels (e.g. `language/inference/accuracy/`) was rejected because:

- **Cartesian-product blowup** — `6 scenarios × 3 stages × 3 types = 54` leaf dirs, most permanently empty (`generative-media/rl`, `retrieval-matching/rl`, …).
- **One path, one axis** — "run all `performance` cases" vs "run all `inference` cases" need different globs; a single model's cases get scattered across many dirs.
- **No room for more axes** — framework/hardware/priority would each demand another level.

This mirrors how vLLM (`tests/models/`), SGLang (`test/registered/`, YAML fields), and MLPerf (metadata) all keep orthogonal axes out of the tree. Directories are created **on demand** — a scenario/model dir exists only when it has real cases (YAGNI), not pre-seeded as empty placeholders.

## Scenarios

| Directory | Scenario | 场景 |
|-----------|----------|------|
| `language/` | Language models (text generation) | 语言模型 |
| `vision-multimodal/` | Vision & multimodal (VLM) | 视觉与多模态 |
| `audio/` | Audio / ASR / TTS | 音频 |
| `scientific-computing/` | Scientific computing / reasoning | 科学计算 |
| `retrieval-matching/` | Retrieval & matching (embedding / reranking) | 检索匹配 |
| `generative-media/` | Image & video generation | 生成式多媒体 |

## Running / selecting cases

The CI selector resolves a filter over `meta` fields into a case list, e.g.:

```bash
# weekly P0 accuracy on CUDA, any scenario/stage
selector --priority P0 --type accuracy --platform cuda

# everything for one model
selector --model qwen3-0.6b
```

See [`tests/language/qwen3-0.6b/greedy_4prompts.yaml`](language/qwen3-0.6b/greedy_4prompts.yaml) for the case format. The `meta` / `resources` / `setup` / `run` / `verify` layout is aligned with the existing `flagos-user-tests` convention, so the shared runner/validator under [`flagos-user-tests/tools/`](../flagos-user-tests/tools/) can be reused.

## Status

Skeleton: one worked example (`language/qwen3-0.6b`) plus empty scenario dirs as entry points. The selector CLI and the full `meta` schema/validator are follow-up work.
