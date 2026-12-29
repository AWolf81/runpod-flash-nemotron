"""Download the GGUF shards for one quant into MODEL_DIR (idempotent).

Usage: python3 download.py <hf_repo> <quant> <model_dir>
Prints the path of the first shard (or the single file) on the last line.
"""

import glob
import os
import sys

from huggingface_hub import snapshot_download


def find_model(model_dir: str, quant: str) -> str | None:
    pattern = os.path.join(model_dir, "**", f"*{quant}*.gguf")
    files = sorted(
        f for f in glob.glob(pattern, recursive=True)
        if "mmproj" not in os.path.basename(f).lower()
    )
    if not files:
        return None
    first = [f for f in files if "-00001-of-" in os.path.basename(f)]
    return first[0] if first else files[0]


def main() -> int:
    repo, quant, model_dir = sys.argv[1], sys.argv[2], sys.argv[3]
    os.makedirs(model_dir, exist_ok=True)

    # snapshot_download skips files that are already complete, so re-running
    # after an interrupted download resumes instead of starting over.
    snapshot_download(
        repo_id=repo,
        allow_patterns=[f"*{quant}*.gguf"],
        ignore_patterns=["*mmproj*"],
        local_dir=model_dir,
        token=os.environ.get("HF_TOKEN") or None,
    )

    path = find_model(model_dir, quant)
    if not path:
        print(f"ERROR: no *{quant}*.gguf found in {repo}", file=sys.stderr)
        return 1
    print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
