"""l10n/part-*.strings 를 합쳐 Sources/ko.lproj/Localizable.strings 를 만든다.

사용법:  python -I l10n/merge_strings.py
같은 키가 여러 파트에 있으면 먼저 나온 파트의 번역을 쓰고 충돌을 출력한다.
"""
import glob
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PARTS = os.path.join(ROOT, "l10n")
OUT = os.path.join(ROOT, "Sources", "ko.lproj", "Localizable.strings")

LINE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;\s*$')
SPEC = re.compile(r"%(?:\d+\$)?(?:\.\d+)?(lld|ld|d|@|lf|f|%)")


def specs(text):
    return sorted(s for s in SPEC.findall(text) if s != "%")


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    merged, conflicts, bad = {}, [], []
    for path in sorted(glob.glob(os.path.join(PARTS, "part-*.strings"))):
        with io.open(path, encoding="utf-8-sig") as handle:
            for number, raw in enumerate(handle, 1):
                line = raw.strip()
                if not line or line.startswith(("//", "/*", "*")):
                    continue
                match = LINE.match(line)
                if not match:
                    bad.append((os.path.basename(path), number, line[:80]))
                    continue
                key, value = match.groups()
                if key in merged:
                    if merged[key] != value:
                        conflicts.append((key, merged[key], value))
                else:
                    merged[key] = value

    mismatched = [k for k, v in merged.items() if specs(k) != specs(v)]

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with io.open(OUT, "w", encoding="utf-8", newline="\n") as handle:
        for key in sorted(merged):
            handle.write('"%s" = "%s";\n' % (key, merged[key]))

    print("%d keys, %d conflicts, %d unparsed, %d specifier mismatches"
          % (len(merged), len(conflicts), len(bad), len(mismatched)))
    for item in conflicts:
        print("CONFLICT", item)
    for item in bad:
        print("UNPARSED", item)
    for key in mismatched:
        print("MISMATCH", key, "=>", merged[key])
    return 1 if bad or mismatched else 0


if __name__ == "__main__":
    sys.exit(main())
