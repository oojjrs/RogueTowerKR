import argparse
import gzip
import hashlib
import shutil
import struct
from pathlib import Path

from build_assets import HASHES, ROOT, source_file


def encode_delta(before, after):
    block = 32
    index = {before[i:i + block]: i for i in range(0, len(before) - block + 1, block)}
    chunks = bytearray()
    cursor = 0
    literal_start = 0
    while cursor + block <= len(after):
        base = index.get(after[cursor:cursor + block])
        if base is None:
            cursor += 1
            continue
        if cursor > literal_start:
            chunks.extend(b'A' + struct.pack('<I', cursor - literal_start) + after[literal_start:cursor])
        length = block
        limit = min(len(before) - base, len(after) - cursor)
        while length + 256 <= limit and before[base + length:base + length + 256] == after[cursor + length:cursor + length + 256]:
            length += 256
        while length < limit and before[base + length] == after[cursor + length]:
            length += 1
        chunks.extend(b'C' + struct.pack('<II', base, length))
        cursor += length
        literal_start = cursor
    if literal_start < len(after):
        chunks.extend(b'A' + struct.pack('<I', len(after) - literal_start) + after[literal_start:])
    header = b'RTKR1' + hashlib.sha256(before).digest() + hashlib.sha256(after).digest() + struct.pack('<I', len(after))
    return gzip.compress(header + chunks + b'E', mtime=0)


def pack_files(game):
    package = ROOT / 'patch'
    package.mkdir(exist_ok=True)
    data = game / 'Rogue Tower_Data'
    for name in HASHES:
        source = source_file(data, name)
        before = source.read_bytes()
        after = (ROOT / '$Trash/built' / name).read_bytes()
        if before == after:
            raise ValueError(f'No translation changes in {name}')
        target = package / (Path(name).name + '.rtkr.gz')
        archive = encode_delta(before, after)
        target.write_bytes(archive)
        print(name, len(archive), hashlib.sha256(after).hexdigest())
    shutil.copyfile(ROOT / 'fonts/OFL.txt', package / 'OFL.txt')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('game', type=Path)
    pack_files(parser.parse_args().game)
