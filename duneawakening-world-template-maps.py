#!/usr/bin/env python3
# © 2026 CubeCoders Limited. All Rights Reserved.
#
# world-template-maps.py UPDATE_MAPS_SH WORLD_TEMPLATE [EXISTING_IDS]
#
# Funcom ships new maps for existing worlds through a migration script
# (scripts/setup/update_maps.sh) that patches the live BattleGroup with
# kubectl, instead of adding them to world-template.yaml. We have no k8s,
# and mock-k8s syncs world_partition from world-template.yaml on every
# start (dropping rows for maps it doesn't list), so those maps never got
# a partition or a server set: travel to them hung (Blood and Ice: Polar
# Sink / PolarCap_1, CB_Dungeon_TheFacility, CB_Halloween_Event_Shipwreck_01).
#
# This applies the same migration to world-template.yaml in place:
#   * every map in update_maps.sh's map_dict missing from worldPartitions
#     gets a 1x1 partition (dimension 0). Its id is the one already in the
#     database for that map (EXISTING_IDS, "map|id" lines) if any, else the
#     next free id, so ids stay stable across starts and updates.
#   * every such map missing from serverGroup sets gets a set copied from
#     the last shipped set, with its map and memory limit from map_dict.
# Maps the template already lists are left untouched, so once Funcom ships
# them in world-template.yaml this becomes a no-op. Idempotent.
import os, re, sys

ENTRY = re.compile(r'^\s*\[\s*"?([^"\]]+?)"?\s*\]\s*=\s*"?([^"\s)]+)"?')


def read_map_dict(path):
    maps, inside = [], False
    with open(path, encoding='utf-8-sig') as f:
        for line in f:
            s = line.strip()
            if not inside:
                inside = s.startswith('map_dict=(')
                continue
            if s.startswith(')'):
                break
            m = ENTRY.match(s)
            if m and m.group(1) not in [n for n, _ in maps]:
                maps.append((m.group(1), m.group(2)))
    return maps


def indent(line):
    return len(line) - len(line.lstrip(' '))


def block(lines, key):
    """(start, end, key_indent) of the list under 'key:' (end exclusive)."""
    for i, line in enumerate(lines):
        if line.strip() == key + ':':
            k = indent(line)
            j = i + 1
            while j < len(lines):
                s = lines[j]
                if s.strip() and indent(s) <= k and not s.lstrip().startswith('- '):
                    break
                if s.strip() and indent(s) < k:
                    break
                j += 1
            return i + 1, j, k
    return None


def items(lines, start, end):
    """Split a YAML block list into [start, end) ranges of its top-level items."""
    first = next((i for i in range(start, end) if lines[i].lstrip().startswith('- ')), None)
    if first is None:
        return [], 0
    ind = indent(lines[first])
    out, cur = [], first
    for i in range(first + 1, end):
        if lines[i].lstrip().startswith('- ') and indent(lines[i]) == ind:
            out.append((cur, i))
            cur = i
    out.append((cur, end))
    return out, ind


def value(line):
    return line.split(':', 1)[1].strip().strip('"\'')


def main():
    upd, tpl = sys.argv[1], sys.argv[2]
    existing = {}
    if len(sys.argv) > 3 and os.path.isfile(sys.argv[3]):
        with open(sys.argv[3]) as f:
            for line in f:
                name, _, pid = line.strip().partition('|')
                if pid.isdigit():
                    existing.setdefault(name.strip(), int(pid))

    wanted = read_map_dict(upd)
    if not wanted:
        print('no maps listed in update_maps.sh; nothing to do')
        return

    with open(tpl, encoding='utf-8', newline='') as f:
        text = f.read()
    nl = '\r\n' if '\r\n' in text else '\n'
    lines = text.splitlines()

    # ---- worldPartitions --------------------------------------------------
    wp = block(lines, 'worldPartitions')
    if not wp:
        sys.exit('worldPartitions not found in world-template.yaml')
    parts, pind = items(lines, wp[0], wp[1])
    have_maps, ids = set(), set()
    for a, b in parts:
        for line in lines[a:b]:
            s = line.strip()
            if s.startswith('- map:'):
                have_maps.add(value(s[2:]))
            elif s.startswith('id:') or s.startswith('- id:'):
                v = value(s.lstrip('- '))
                if v.isdigit():
                    ids.add(int(v))
    ids |= {i for m, i in existing.items() if m in have_maps}
    p = ' ' * pind
    new_parts, added = [], []
    for name, _ in wanted:
        if name in have_maps:
            continue
        pid = existing.get(name)
        if pid is None or pid in ids:
            pid = max(ids | set(existing.values()) | {0}) + 1
        ids.add(pid)
        new_parts += [f'{p}- map: {name}', f'{p}  partitions:', f'{p}  - dimension: 0',
                      f'{p}    disable: false', f'{p}    id: {pid}', f'{p}    maxX: 1',
                      f'{p}    maxY: 1', f'{p}    minX: 0', f'{p}    minY: 0']
        added.append(f'{name}={pid}')

    # ---- serverGroup sets -------------------------------------------------
    st = block(lines, 'sets')
    new_sets, set_added = [], []
    if st:
        sets, sind = items(lines, st[0], st[1])
        if sets:
            have_sets = set()
            for a, b in sets:
                for line in lines[a:b]:
                    s = line.lstrip('- ').strip() if indent(line) == sind else line.strip()
                    if indent(line) in (sind, sind + 2) and s.startswith('map:'):
                        have_sets.add(value(s))
            a, b = sets[-1]
            proto = lines[a:b]
            for name, mem in wanted:
                if name in have_sets:
                    continue
                out, in_limits, has_dedicated = [], False, False
                for line in proto:
                    s = line.strip()
                    if indent(line) in (sind, sind + 2) and s.lstrip('- ').startswith('map:'):
                        line = line[:line.index('map:')] + f'map: {name}'
                    elif s == 'limits:':
                        in_limits = True
                    elif in_limits and s.startswith('memory:'):
                        line = line[:line.index('memory:')] + f'memory: {mem}'
                        in_limits = False
                    elif s.startswith('dedicatedScaling:'):
                        line = line[:line.index('dedicatedScaling:')] + 'dedicatedScaling: true'
                        has_dedicated = True
                    out.append(line)
                if not has_dedicated:
                    out.insert(1, ' ' * (sind + 2) + 'dedicatedScaling: true')
                new_sets += out
                set_added.append(name)

    if not added and not new_sets:
        print(f'already lists all {len(wanted)} update_maps.sh maps')
        return

    # Insert from the bottom up so earlier indices stay valid.
    if st and new_sets and st[1] > wp[1]:
        lines[st[1]:st[1]] = new_sets
        lines[wp[1]:wp[1]] = new_parts
    else:
        lines[wp[1]:wp[1]] = new_parts
        if st and new_sets:
            lines[st[1]:st[1]] = new_sets

    tmp = tpl + '.tmp'
    with open(tmp, 'w', encoding='utf-8', newline='') as f:
        f.write(nl.join(lines) + nl)
    os.replace(tmp, tpl)
    print('added partitions: ' + (', '.join(added) or 'none')
          + '; added server sets: ' + (', '.join(set_added) or 'none'))


if __name__ == '__main__':
    main()
