"""Compare tracked source structure at two Git revisions, without checking either out."""
import argparse
import collections
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PREFIXES = {'ios-app/IbiliApp/Sources/': 'Swift', 'core/rust/crates/': 'Rust',
            'ios-app/IbiliApp/Tests/': 'Tests'}
ENGINEERING = {'.toml', '.yml', '.sh', '.py', '.h', '.swift'}
# Named functions and initializers only. Use the closing brace at the same
# indentation. One-line bodies, closures, computed properties etc. are outside
# this measure. Nested local functions are included in their parent's span.
FUNCTION = re.compile(r'^([ \t]*)(?:(?:@\w+|[a-z]+(?:\(\w+\))?|extern "C")\s+)*'
                      r'(?:(?:func|fn)\s+(\w+)|(init|deinit)\b)')


def git(*args):
    return subprocess.check_output(['git', *args], cwd=ROOT)


def sources(revision):
    tree = git('ls-tree', '-r', revision).decode().splitlines()
    items = []
    for row in tree:
        prefix, name = row.split('\t', 1)
        extension = Path(name).suffix
        if extension not in ENGINEERING | {'.rs'} or name.startswith('ios-app/ThirdParty/'):
            continue
        group = 'Engineering'
        if extension in ('.swift', '.rs'):
            group = next((v for k, v in PREFIXES.items() if name.startswith(k)), group)
        items.append((prefix.split()[2], group, name))
    result = subprocess.check_output(
        ['git', 'cat-file', '--batch'], cwd=ROOT, input=''.join(k + '\n' for k, _, _ in items).encode())
    pos = 0
    for _, group, name in items:
        end = result.index(b'\n', pos)
        size = int(result[pos:end].split()[-1])
        pos = end + 1
        yield group, name, result[pos:pos+size].decode().splitlines()
        pos += size + 1


def functions(lines):
    current = None
    for n, line in enumerate(lines, 1):
        if current:
            start, indent, name = current
            if line.rstrip() == indent + '}':
                yield n - start + 1, start, name
                current = None
            elif line.strip() and not line.startswith(indent + ' ') and not line.startswith(indent + '\t'):
                if not line.startswith((indent + ')', indent + '{', indent + 'where')):
                    current = None
        if current is None and (m := FUNCTION.match(line)) and not line.rstrip().endswith('}'):
            current = n, m[1], m[2] or m[3]


def audit(revision, detail):
    print(git('rev-parse', '--short', revision).decode().strip())
    files = collections.defaultdict(list)
    spans = collections.defaultdict(list)
    for group, name, lines in sources(revision):
        files[group].append((len(lines), name))
        if group in ('Rust', 'Swift'):
            spans[group].extend((n, name, pos, fn) for n, pos, fn in functions(lines))
    for group in sorted(files):
        lengths = [n for n, _ in files[group]]
        large = [n - 1000 for n in lengths if n > 1000]
        long = [n - 100 for n, *_ in spans[group] if n > 100]
        print(group, 'files', len(lengths), 'lines', sum(lengths), 'max', max(lengths),
              'over1000', len(large), 'excess', sum(large),
              'over100fn', len(long), 'excess', sum(long))
        if detail:
            for n, name, pos, fn in sorted(spans[group], reverse=True):
                if n > 100:
                    print(f'  {n}  {name}:{pos}  {fn}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('revisions', nargs='*', default=['HEAD'])
    parser.add_argument('--detail', action='store_true')
    args = parser.parse_args()
    for rev in args.revisions:
        audit(rev, args.detail)
