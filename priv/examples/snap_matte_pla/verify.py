"""Render/check a disposable trophy copy and export oriented STL files, without model calls."""
import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
sys.path.insert(0, str(REPO / 'plugins/compliant/tests'))
sys.path.insert(0, str(REPO / 'py/src'))
import compliant_rig as rig
from clay_py.mechanics import mechanics
import trimesh


def verify(work: Path, baseline=False):
    if not work.name.startswith('zt_'):
        raise ValueError('Only a disposable zt_ project may be written')
    work.mkdir(parents=True, exist_ok=True)
    scene = json.loads((HERE / 'scene.json').read_text())
    (work / '.clay').mkdir(exist_ok=True)
    (work / '.clay/clay.scad').write_text(rig.CLAY_SCAD)
    (work / '.clay/scene.json').write_text(json.dumps(scene, indent=2))
    code = (HERE / 'football_trophy.scad').read_text()
    if baseline:
        code = code.replace('snap_depth = 13;', 'snap_depth = 11;').replace('snap_bend = 0.5;', 'snap_bend = 0.3;').replace('snap_return = 75;', 'snap_return = 45;').replace('snap_seat_clear = 0.4;', 'snap_seat_clear = 0.1;')
    (work / 'football_trophy.scad').write_text(code)
    objects = {}
    for o in scene['objects']:
        objects[o['id']] = {
            'part': o['source']['defines']['part'],
            'parent': o.get('parent'), 'anchor': o.get('anchor'), 'at': o.get('at'),
            'translate': o['transform']['translate'], 'rotate': o['transform']['rotate'],
            'print_rotate': o['print']['rotate'], 'material': o['print']['material'],
        }
    rendered = {oid: rig.render(code, o['part'], work / '.clay/out/objects' / oid, header='') for oid, o in objects.items()}
    warnings = {oid: r['warnings'] for oid, r in rendered.items() if r['warnings']}
    if warnings:
        raise RuntimeError(warnings)
    world = rig.place(objects, rendered)
    spec = rig.spec(objects, scene['joints'], rendered, world, work)
    spec['limits'] = {'line_width_mm': .4, 'push_n': 40, 'hold_n': 2}
    out = work / '.clay/out/mechanics'
    out.mkdir(parents=True, exist_ok=True)
    sp = out / 'spec.json'
    sp.write_text(json.dumps(spec, indent=2))
    report = mechanics(sp, out)
    (out / 'report.json').write_text(json.dumps(report, indent=2))
    export = work / 'export/stl'
    export.mkdir(parents=True, exist_ok=True)
    for oid, r in rendered.items():
        mesh = trimesh.load_mesh(r['stl'])
        mesh.apply_transform(rig.matrix(rotate=objects[oid]['print_rotate']))
        mesh.apply_translation([-mesh.bounds[0,0], -mesh.bounds[0,1], -mesh.bounds[0,2]])
        mesh.export(export / f'{oid}.stl')
    coupon = rig.render((HERE / 'coupon.scad').read_text(), 'plate', work / 'coupon', header='',
                        sources={'football_trophy.scad': code})
    if coupon['warnings']:
        raise RuntimeError(coupon['warnings'])
    (work / 'coupon.scad').write_text((HERE / 'coupon.scad').read_text())
    trimesh.load_mesh(coupon['stl']).export(work / 'export/snap_coupon.stl')
    print(report['summary'])
    for j in report['joints']:
        if f := j.get('flex'):
            print(j['id'], {k: f.get(k) for k in ['length_mm','deflection_mm','tol_mm','loose_interference_mm','return_deg','strain','limit','hold_n','push_n']})
    print('Issues:', [(i['code'], i.get('joint')) for i in report['issues']])
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('work', type=Path)
    parser.add_argument('--baseline', action='store_true')
    args = parser.parse_args()
    verify(args.work.resolve(), args.baseline)
