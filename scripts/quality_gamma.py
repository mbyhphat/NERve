# /// script
# requires-python = ">=3.11,<3.12"
# dependencies = ["pygamma-agreement==0.5.9", "pyannote.core<6", "numpy<2"]
# ///
"""Run with uv run scripts/quality_gamma.py agreement.zip. Reports gamma by fixed panel."""
import json
import math
import sys
from collections import defaultdict
from zipfile import ZipFile

import numpy as np
from pyannote.core import Segment
from pygamma_agreement import CombinedCategoricalDissimilarity, Continuum


def compute(rows, seed):
    panels = defaultdict(list)
    excluded = 0
    for row in rows:
        answers = sorted(row["answers"], key=lambda a: a["reviewer"])
        if len({a["body"]["text"] for a in answers}) != 1:
            excluded += 1
            continue
        panels[tuple(a["reviewer"] for a in answers)].append(answers)
    results = []
    for reviewers, units in panels.items():
        np.random.seed(seed)
        continuum = Continuum()
        offset = 0
        counts = dict.fromkeys(reviewers, 0)
        for answers in units:
            for answer in answers:
                for tag in answer["body"]["annotations"]:
                    span = Segment(offset + tag["start"], offset + tag["end"])
                    continuum.add(answer["reviewer"], span, tag["label"])
                    counts[answer["reviewer"]] += 1
            offset += len(answers[0]["body"]["text"].encode("utf-16-le")) // 2 + 1
        gamma = None
        if min(counts.values()) > 0 and sum(counts.values()) > len(reviewers):
            dissimilarity = CombinedCategoricalDissimilarity(alpha=1, beta=1)
            result = continuum.compute_gamma(dissimilarity, n_samples=30)
            if math.isfinite(result.gamma):
                gamma = float(result.gamma)
        results.append(dict(reviewers=reviewers, samples=len(units), mentions=counts, gamma=gamma))
    return dict(panels=results, excluded_text_mismatch=excluded, seed=seed, n_samples=30,
                method="pygamma-agreement 0.5.9, alpha=beta=1, UTF-16, one-unit separator")


if __name__ == "__main__":
    with ZipFile(sys.argv[1]) as archive:
        config = json.loads(archive.read("experiment_config.json"))
        with archive.open("submissions.jsonl") as data:
            print(json.dumps(compute(map(json.loads, data), config["seed"]), indent=2))
