"""Download the GGUF shards for one quant into a directory (idempotent).

Usage:
  python3 download.py <hf_repo> <quant> <model_dir>   download, print first shard path
  python3 download.py --size <hf_repo> <quant>        print total bytes of the quant

The download prints the path of the first shard (or the single file) on the
last line of stdout. Progress bars go to stderr.
"""

import fnmatch
import glob
import os
import sys

from huggingface_hub import HfApi, snapshot_download


def patterns(quant: str) -> list[str]:
    return [f"*{quant}*.gguf"]


def is_model_file(name: str, quant: str) -> bool:
    base = os.path.basename(name).lower()
    return (
        "mmproj" not in base
        and any(fnmatch.fnmatch(name, p) for p in patterns(quant))
    )


def find_model(model_dir: str, quant: str) -> str | None:
    files = sorted(
        f for f in glob.glob(os.path.join(model_dir, "**", "*.gguf"), recursive=True)
        if is_model_file(f, quant)
    )
    if not files:
        return None
    first = [f for f in files if "-00001-of-" in os.path.basename(f)]
    return first[0] if first else files[0]


def total_size(repo: str, quant: str) -> int:
    info = HfApi().model_info(repo, files_metadata=True, token=os.environ.get("HF_TOKEN") or None)
    return sum(
        (s.size or 0) for s in (info.siblings or [])
        if is_model_file(s.rfilename, quant)
    )


def download(repo: str, quant: str, model_dir: str) -> int:
    os.makedirs(model_dir, exist_ok=True)
    # snapshot_download skips files that are already complete, so re-running
    # after an interrupted download resumes instead of starting over.
    snapshot_download(
        repo_id=repo,
        allow_patterns=patterns(quant),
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


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--size":
        print(total_size(sys.argv[2], sys.argv[3]))
        return 0
    if len(sys.argv) == 4:
        return download(sys.argv[1], sys.argv[2], sys.argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
