"""P0 lightweight deterministic validators + P1 quality evaluator plugin contract.

P0 Validators (shipped in MVP):
- valid_json
- json_schema (required fields & top-level type validation)
- regex
- exact_match
- expected_contains
- token_parity_vs_baseline

P1 Evaluators (planned next step via BaseEvaluator plugin interface):
- llm_judge (LLM-as-a-Judge with rubrics)
- rouge_l / rouge_1 / rouge_2
- bleu / chrf / bertscore / perplexity
- accuracy_mcq (MMLU, GSM8K, VQA)
"""

from __future__ import annotations

import json
import re
from abc import ABC, abstractmethod
from typing import Any

from .models import DatasetItem, EvaluationScore


def _extract_json_candidate(text: str) -> str:
    stripped = text.strip()
    fence = re.search(r"```(?:json)?\s*([\s\S]*?)```", stripped)
    if fence:
        return fence.group(1).strip()
    return stripped


def validate_json(output_text: str) -> EvaluationScore:
    candidate = _extract_json_candidate(output_text)
    try:
        parsed = json.loads(candidate)
        if isinstance(parsed, (dict, list)):
            return EvaluationScore(
                metric_name="valid_json", passed=True, score=1.0, detail="JSON: VALID"
            )
        return EvaluationScore(
            metric_name="valid_json", passed=False, score=0.0, detail="JSON: SCALAR"
        )
    except Exception as exc:
        return EvaluationScore(
            metric_name="valid_json",
            passed=False,
            score=0.0,
            detail=f"JSON: INVALID ({exc})",
        )


def validate_json_schema(output_text: str, schema: dict[str, Any]) -> EvaluationScore:
    candidate = _extract_json_candidate(output_text)
    try:
        parsed = json.loads(candidate)
    except Exception as exc:
        return EvaluationScore(
            metric_name="json_schema", passed=False, score=0.0, detail=f"Parse error: {exc}"
        )
    expected_type = schema.get("type")
    if expected_type == "object" and not isinstance(parsed, dict):
        return EvaluationScore(
            metric_name="json_schema", passed=False, score=0.0, detail="Expected JSON object"
        )
    if expected_type == "array" and not isinstance(parsed, list):
        return EvaluationScore(
            metric_name="json_schema", passed=False, score=0.0, detail="Expected JSON array"
        )
    missing = [
        key for key in schema.get("required", []) if isinstance(parsed, dict) and key not in parsed
    ]
    if missing:
        return EvaluationScore(
            metric_name="json_schema",
            passed=False,
            score=0.0,
            detail=f"Missing required keys: {', '.join(missing)}",
        )
    return EvaluationScore(
        metric_name="json_schema", passed=True, score=1.0, detail="Schema keys satisfied"
    )


def validate_contains(output_text: str, expected: str) -> EvaluationScore:
    ok = expected.lower() in output_text.lower()
    return EvaluationScore(
        metric_name="expected_contains",
        passed=ok,
        score=1.0 if ok else 0.0,
        detail=f"{'Found' if ok else 'Missing'} '{expected}'",
    )


def validate_exact_match(output_text: str, expected: str) -> EvaluationScore:
    ok = output_text.strip().lower() == expected.strip().lower()
    return EvaluationScore(
        metric_name="exact_match",
        passed=ok,
        score=1.0 if ok else 0.0,
        detail="Exact match" if ok else "Mismatch",
    )


def validate_regex(output_text: str, pattern: str) -> EvaluationScore:
    try:
        ok = re.search(pattern, output_text, re.IGNORECASE | re.MULTILINE) is not None
    except re.error as exc:
        return EvaluationScore(
            metric_name="regex",
            passed=False,
            score=0.0,
            detail=f"Invalid regex '{pattern}': {exc}",
        )
    return EvaluationScore(
        metric_name="regex",
        passed=ok,
        score=1.0 if ok else 0.0,
        detail=f"Pattern {'matched' if ok else 'not matched'}: {pattern}",
    )


def validate_token_parity(output_text: str, reference_text: str) -> EvaluationScore:
    """Compute deterministic whitespace-token parity against a baseline run output."""
    a = output_text.strip().split()
    b = reference_text.strip().split()
    if not a and not b:
        return EvaluationScore(
            metric_name="token_parity", passed=True, score=1.0, detail="100.0% parity"
        )
    total = max(len(a), len(b), 1)
    matches = sum(1 for x, y in zip(a, b) if x == y)
    ratio = matches / total
    return EvaluationScore(
        metric_name="token_parity",
        passed=ratio >= 0.95,
        score=round(ratio, 4),
        detail=f"{ratio * 100:.1f}% token parity ({matches}/{total})",
    )


def run_p0_validators(
    item: DatasetItem,
    output_text: str,
    dataset_validators: list[str] | None = None,
    reference_output: str | None = None,
    json_mode_enabled: bool = False,
) -> list[EvaluationScore]:
    """Execute all applicable P0 lightweight validators for a generated output."""
    requested = set(dataset_validators or []) | set(item.validators or [])
    scores: list[EvaluationScore] = []

    if (
        "valid_json" in requested
        or ("valid_json_when_requested" in requested and (json_mode_enabled or item.json_mode))
        or item.json_mode
    ):
        scores.append(validate_json(output_text))

    if item.json_schema and ("json_schema" in requested or item.json_mode):
        scores.append(validate_json_schema(output_text, item.json_schema))

    if item.expected_contains:
        scores.append(validate_contains(output_text, item.expected_contains))

    if item.expected_answer and "exact_match" in requested:
        scores.append(validate_exact_match(output_text, item.expected_answer))

    if item.regex_pattern:
        scores.append(validate_regex(output_text, item.regex_pattern))

    if reference_output is not None and (
        "token_parity" in requested or "token_parity_vs_baseline" in requested
    ):
        scores.append(validate_token_parity(output_text, reference_output))

    return scores


class BaseEvaluator(ABC):
    """P1 Next-Step plugin interface for rich quality & accuracy evaluation.

    Planned P1 plugins:
    - LlmJudgeEvaluator (local/API judge with structured rubrics)
    - RougeEvaluator (ROUGE-1 / ROUGE-2 / ROUGE-L)
    - BleuEvaluator (sacreBLEU / chrF)
    - McqAccuracyEvaluator (MMLU / GSM8K / VQA)
    """

    name: str

    @abstractmethod
    async def evaluate(
        self, item: DatasetItem, output_text: str, context: dict[str, Any]
    ) -> EvaluationScore:
        ...


PLANNED_P1_EVALUATORS = [
    {
        "id": "llm_judge",
        "name": "LLM-as-a-Judge",
        "status": "planned_p1",
        "description": "Rubric-driven scoring using a local or API judge model.",
    },
    {
        "id": "rouge",
        "name": "ROUGE (1 / 2 / L)",
        "status": "planned_p1",
        "description": "Summarization & overlap recall/F1 against reference targets.",
    },
    {
        "id": "bleu",
        "name": "BLEU / chrF",
        "status": "planned_p1",
        "description": "Translation and exact n-gram precision evaluation.",
    },
    {
        "id": "accuracy_mcq",
        "name": "Standard Accuracy (MMLU / GSM8K / VQA)",
        "status": "planned_p1",
        "description": "Structured benchmark accuracy for Speed-vs-Quality Pareto plots.",
    },
]
