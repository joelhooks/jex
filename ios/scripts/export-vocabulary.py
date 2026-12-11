"""Pipe 'hex vocabulary list --json' into a private, reviewable .hexwords file."""
import argparse
import json
import os
from pathlib import Path
import sys
import unicodedata

MAX_BYTES = 8 * 1024 * 1024


def spelling(value):
    if not isinstance(value, str):
        raise ValueError("expected a spelling")
    value = " ".join(unicodedata.normalize("NFC", value).split())
    if not 1 <= len(value) <= 64 or not any(c.isalnum() for c in value):
        raise ValueError("invalid or overlong spelling")
    return value


def convert(reply, include_aliases):
    if not isinstance(reply, dict) or reply.get("status") != "vocabulary":
        raise ValueError("expected a successful hex vocabulary list --json response")
    entries = reply.get("entries")
    if not isinstance(entries, list) or not 1 <= len(entries) <= 500:
        raise ValueError("expected 1–500 terms")
    vocabulary = []
    for entry in entries:
        if not isinstance(entry, dict):
            raise ValueError("invalid vocabulary entry")
        item = {"term": spelling(entry.get("term"))}
        if include_aliases:
            aliases = entry.get("sounds_like", [])
            if not isinstance(aliases, list) or len(aliases) > 16:
                raise ValueError("expected at most 16 sound-alikes per term")
            if aliases:
                item["soundsLike"] = [spelling(s) for s in aliases]
                if any(len(s.split()) > 8 for s in item["soundsLike"]):
                    raise ValueError("sound-alike exceeds eight words")
        vocabulary.append(item)
    return {"format": "hex.words", "version": 1, "vocabulary": vocabulary}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="new .hexwords file outside your repository")
    parser.add_argument("--include-sounds-like", action="store_true",
                        help="include dictation replacement rules for review on the phone")
    args = parser.parse_args()
    if args.destination.suffix != ".hexwords":
        parser.error("destination must end in .hexwords")
    try:
        raw = sys.stdin.buffer.read(MAX_BYTES + 1)
        if len(raw) > MAX_BYTES:
            raise ValueError("input exceeds 8 MiB")
        words = convert(json.loads(raw.decode("utf-8")), args.include_sounds_like)
        data = (json.dumps(words, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
        with open(args.destination, "xb", opener=lambda p, f: os.open(p, f, 0o600)) as output:
            output.write(data)
    except (OSError, ValueError, RecursionError) as error:
        parser.error(str(error))
    terms = words["vocabulary"]
    rules = sum(len(t.get("soundsLike", [])) for t in terms)
    print(f"Exported {len(terms)} terms and {rules} replacement rules. Review in Jex before adding.")


if __name__ == "__main__":
    main()
