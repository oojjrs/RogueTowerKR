import argparse
import collections
import hashlib
import io
import json
import re
import struct
from pathlib import Path

import UnityPy
from fontTools.ttLib import TTFont
from UnityPy.helpers.TypeTreeGenerator import TypeTreeGenerator

ROOT = Path(__file__).resolve().parents[1]
HASHES = {
    'level0': '419b7d10c6299e9581435b6a33c4dcfb4c8e49f88190d36f23b0301ab6fc7c81',
    'level1': '7aeeb821a2f68040e75163f294c4b2b0641c51108519dcac3900d7a6fce2b8db',
    'sharedassets0.assets': 'ba779f215ae9dd292acfe1e130a8a975c3b6b7e0a6c4fd673f2b707d56f12592',
    'sharedassets1.assets': '708afc53f0b386105dfc1d47ce8206079456a950e50a9c4bf0a2c76a97a95c38',
    'Managed/Assembly-CSharp.dll': '2be8595cce3a43f6f258c540dbc5107389dc71892a30109e36de5953b3b1cafa',
}
CARD_TYPES = {
    'TowerUpgradeCard', 'DOTUpgradeCard', 'MonsterUpgradeCard', 'ManaGenUpgradeCard',
    'TowerUnlockCard', 'HauntedHouseUpgrade', 'TreeUpgradeCard', 'MaxHealthUpgradeCard',
    'UniversityUpgrade',
}


def read_translation(name):
    return json.loads((ROOT / 'translation' / name).read_text(encoding='utf8'))


def source_file(game_data, name):
    path = game_data / name
    for candidate in (path, Path(str(path) + '.roguetowerkr-original')):
        if candidate.is_file() and hashlib.sha256(candidate.read_bytes()).hexdigest() == HASHES[name]:
            return candidate
    raise ValueError(f'Original Steam build 10956742 required: {path}')


def packed(text):
    data = text.encode('utf8')
    return struct.pack('<I', len(data)) + data + bytes(-len(data) % 4)


def unpacked(raw, offset):
    size, = struct.unpack_from('<I', raw, offset)
    end = offset + 4 + size
    if end > len(raw):
        raise ValueError(f'String exceeds object at {offset}')
    return raw[offset + 4:end].decode('utf8'), end + (-size % 4)


def array_edits(raw, start, counts, translations):
    edits = []
    p = start
    for required in counts:
        count, = struct.unpack_from('<I', raw, p)
        if count != required:
            raise ValueError(f'Unexpected string array length at {p}: {count}')
        p += 4
        for _ in range(count):
            text, end = unpacked(raw, p)
            edits.append((p, end, packed(translations[text])))
            p = end
    return edits


def patch_assets(game_data, output):
    names = read_translation('names.json')
    descriptions = read_translation('descriptions.json')
    dialogue = read_translation('dialogue.json')
    labels = names | descriptions
    gen = TypeTreeGenerator('2021.1.11f1')
    gen.load_local_dll_folder(str(game_data / 'Managed'))
    korean_font = (ROOT / 'fonts/NanumGothic-Bold.ttf').read_bytes()
    font = TTFont(io.BytesIO(korean_font))
    charmap = font.getBestCmap()
    used_chars = set(''.join([*names.values(), *descriptions.values(), *dialogue.values()]))
    dyn = read_translation('dynamic.json')
    for values in dyn['literals'].values():
        used_chars.update(''.join(values.values()))
    for term in dyn['priority'].values():
        if isinstance(term, str):
            used_chars.update(term)
    missing = sorted(c for c in used_chars if c.isprintable() and ord(c) not in charmap)
    if missing:
        raise ValueError(f'Missing glyphs: {missing}')
    print(f'Korean glyph coverage: {len({c for c in used_chars if "가" <= c <= "힣"})} syllables')
    for filename in list(HASHES)[:-1]:
        source = source_file(game_data, filename)
        env = UnityPy.load(str(source))
        asset = env.file
        if asset.unity_version != '2021.1.11f1':
            raise ValueError(asset.unity_version)
        counts = collections.Counter()
        scripts = {}
        expected = {}
        for obj in asset.objects.values():
            if obj.type.name == 'Font' and filename == 'sharedassets0.assets' and obj.path_id == 420:
                native = obj.read_typetree()
                if native['m_Name'] != 'Acme-Regular' or native['m_CharacterRects']:
                    raise ValueError('Unexpected original font')
                native['m_Name'] = 'NanumGothic-Bold'
                native['m_FontNames'] = ['NanumGothic', 'Malgun Gothic']
                native['m_FontData'] = korean_font
                metric = font['hhea']
                scale = native['m_FontSize'] / font['head'].unitsPerEm
                native['m_Ascent'] = metric.ascent * scale
                native['m_Descent'] = metric.descent * scale
                native['m_LineSpacing'] = (metric.ascent - metric.descent + metric.lineGap) * scale
                expected[obj.path_id] = obj.save_typetree(native)
                counts['embedded font'] += 1
                continue
            if obj.type.name != 'MonoBehaviour':
                continue
            header = obj.read(check_read=False)
            identity = (header.m_Script.m_FileID, header.m_Script.m_PathID)
            if identity not in scripts:
                script = header.m_Script.deref().read()
                scripts[identity] = (script.m_AssemblyName, '.'.join(filter(None, [script.m_Namespace, script.m_ClassName])))
            assembly, kind = scripts[identity]
            raw = obj.get_raw_data()
            edits = []
            if kind == 'UnityEngine.UI.Text':
                row = obj.read_typetree(gen.get_nodes_up(assembly, kind))
                text, end = unpacked(raw, 144)
                if text != row['m_Text'] or end != len(raw):
                    raise ValueError(f'Text layout at {filename}:{obj.path_id}')
                if re.search(r'[A-Za-z]', text):
                    edits.append((144, end, packed(labels[text])))
                    counts['text'] += 1
                font_id, font_path = struct.unpack_from('<iq', raw, 88)
                if row['m_FontData']['m_Font'] != {'m_FileID': font_id, 'm_PathID': font_path}:
                    raise ValueError(f'Font layout at {filename}:{obj.path_id}')
                if font_path == 10102:
                    if asset.externals[font_id - 1].path.lower() != 'library/unity default resources':
                        raise ValueError('Unexpected built-in font')
                    link = next(i for i, ext in enumerate(asset.externals, 1) if ext.path == 'sharedassets0.assets')
                    edits.append((88, 100, struct.pack('<iq', link, 420)))
                    counts['built-in font redirects'] += 1
                elif font_path != 420:
                    raise ValueError(f'Unrecognized font {font_path}')
            elif kind in CARD_TYPES:
                row = obj.read_typetree(gen.get_nodes_up(assembly, kind))
                key, key_end = unpacked(raw, 32)
                title_at = key_end + 8
                title, title_end = unpacked(raw, title_at)
                desc_at = title_end + 12
                desc, desc_end = unpacked(raw, desc_at)
                if (key, title, desc) != (row['unlockName'], row['title'], row['description']):
                    raise ValueError(f'Unexpected {kind} at {obj.path_id}')
                edits.extend([(title_at, title_end, packed(names[title])), (desc_at, desc_end, packed(descriptions[desc]))])
                counts['cards'] += 1
            elif kind in ('Enemy', 'BattleCry'):
                field = 'name' if kind == 'Enemy' else 'battleCryText'
                row = obj.read_typetree(gen.get_nodes_up(assembly, kind))
                value = row[field]
                if value:
                    old = packed(value)
                    if raw[32:].count(old) != 1:
                        raise ValueError(f'Ambiguous {kind}.{field} at {obj.path_id}')
                    pos = raw.index(old, 32)
                    edits.append((pos, pos + len(old), packed(dialogue[value])))
                    counts[kind] += 1
            elif kind == 'LevelLoader':
                edits = array_edits(raw, 68, [12], descriptions)
                counts['tips'] += len(edits)
            elif kind == 'SpawnManager':
                edits = array_edits(raw, 996, [5] * 9, dialogue)
                counts['boss names'] += len(edits)
            elif kind == 'SecretMessage':
                entries, = struct.unpack_from('<I', raw, 44)
                if entries not in (0, 16):
                    raise ValueError(f'Secret message array at {obj.path_id}')
                edits = array_edits(raw, 44, [entries], dialogue)
                counts['secret messages'] += len(edits)
            if edits:
                for start, end, change in sorted(edits, reverse=True):
                    raw = raw[:start] + change + raw[end:]
                obj.set_raw_data(raw)
                expected[obj.path_id] = raw
        data = asset.save()
        checked = UnityPy.load(data).file
        if set(checked.objects) != set(asset.objects):
            raise ValueError(f'Object inventory changed for {filename}')
        for path_id, obj in asset.objects.items():
            if checked.objects[path_id].get_raw_data() != expected.get(path_id, obj.get_raw_data()):
                raise ValueError(f'Object mismatch in {filename}:{path_id}')
        (output / filename).write_bytes(data)
        print(filename, dict(counts))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('game', type=Path)
    args = parser.parse_args()
    destination = ROOT / '$Trash/built'
    destination.mkdir(parents=True, exist_ok=True)
    patch_assets(args.game / 'Rogue Tower_Data', destination)
