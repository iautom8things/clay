"""Printed-scale regressions use rendered mating meshes and the production sweep/check."""
import importlib.util
import json
from pathlib import Path

import pytest
import numpy as np
import trimesh
import compliant_rig as rig
from clay_py import mechanics_flex as flex
from clay_py.mechanics import mechanics

EXAMPLE = rig.REPO / 'priv/examples/snap_matte_pla'
spec = importlib.util.spec_from_file_location('snap_example', EXAMPLE / 'verify.py')
example = importlib.util.module_from_spec(spec)
spec.loader.exec_module(example)


@pytest.fixture(scope='module')
def trophies(tmp_path_factory):
    work = tmp_path_factory.mktemp('snap-trophy')
    return {
        'old': example.verify(work / 'zt_control', baseline=True),
        'new': example.verify(work / 'zt_revised'),
        'work': work,
    }


def test_real_trophy_control_is_weak_in_matte_despite_valid_sequence(trophies):
    report = trophies['old']
    snaps = [j for j in report['joints'] if j['type'] == 'snap']
    assert len(snaps) == 6
    assert report['sequence']['ok'] and len(report['sequence']['steps']) == 9
    assert {i['joint'] for i in report['issues'] if i['code'] == 'weak_hold'} == {j['id'] for j in snaps}
    for j in snaps:
        f = j['flex']
        assert f['measured'] and f['catches'] == 2
        assert f['length_mm'] == pytest.approx(8.22, abs=.05)
        assert f['deflection_mm'] == pytest.approx(.292, abs=.01)
        assert f['tol_mm'] == .2 and f['mu_low'] == 0
        assert 0 < f['hold_n'] < 5


def test_revised_trophy_has_retention_and_strain_margin(trophies):
    report = trophies['new']
    assert report['issues'] == []
    assert report['sequence']['ok'] and len(report['sequence']['steps']) == 9
    snaps = [j['flex'] for j in report['joints'] if j['type'] == 'snap']
    assert len(snaps) == 6
    for f in snaps:
        assert f['measured'] and f['hold_n'] >= 5
        assert f['strain'] <= .85 * f['limit']
        assert f['loose_interference_mm'] > .25 and f['mu_low'] == 0
    assert max(s['force_n'] or 0 for s in report['sequence']['steps']) < 40
    for path in (trophies['work'] / 'zt_revised/export/stl').glob('*.stl'):
        mesh = trimesh.load_mesh(path)
        assert mesh.is_watertight and mesh.volume > 0, path


def test_coupon_fits_one_mini_plate_and_contains_nine_pins_and_sockets(trophies):
    mesh = trimesh.load_mesh(trophies['work'] / 'zt_revised/export/snap_coupon.stl')
    assert mesh.is_watertight and mesh.volume > 0
    assert len(mesh.split()) == 18
    assert all(mesh.extents[:2] < 168)
    assert mesh.bounds[0, 2] == pytest.approx(0, abs=.01)


@pytest.mark.parametrize('orientation', ['up', 'down', 'sloped'])
@pytest.mark.parametrize('scale', [1, .5])
def test_paired_coupon_sweep_uses_printed_scale(scale, orientation, tmp_path):
    code = (EXAMPLE / 'coupon.scad').read_text().replace('if (part == "pin")', f'scale({scale}) if (part == "pin")')
    code = code.replace('orientation = "up";', f'orientation = "{orientation}";')
    sources = {'football_trophy.scad': (EXAMPLE / 'football_trophy.scad').read_text()}
    socket = rig.render(code, 'socket', tmp_path / 'socket', header='', sources=sources)
    pos, turn = socket['anchors']['socket_1']
    objects = {
        'socket': {'part': 'socket', 'print_rotate': [0, 0, 0], 'material': 'pla_matte'},
        'pin': {'part': 'pin', 'translate': [v * scale for v in pos], 'rotate': turn, 'print_rotate': [0, 90, 0], 'material': 'pla_matte'},
    }
    rendered = {'socket': socket, 'pin': rig.render(code, 'pin', tmp_path / 'pin', header='', sources=sources)}
    s = rig.spec(objects, [{'id': 'snap', 'type': 'snap', 'a': 'pin', 'b': 'socket', 'flex': {'body': 'pin', 'axis': [0, 0, 1]}}], rendered, rig.place(objects, rendered), tmp_path)
    path = tmp_path / 'spec.json'; path.write_text(json.dumps(s))
    report = mechanics(path, tmp_path / 'out')
    f = report['joints'][0]['flex']
    assert f['measured']
    if scale == 1:
        assert f['hold_n'] >= 5 and f['strain'] <= .85 * f['limit']
        assert not [i for i in report['issues'] if i['severity'] in ('error', 'warning')]
    else:
        assert f['hold_n'] < 5
        assert 'weak_hold' in {i['code'] for i in report['issues']}


@pytest.mark.parametrize('orientation,host,anchor', [
    ('up', 'stand', 'pin_1'),
    ('down', 'ball_left', 'pin_1'),
    ('sloped', 'ball_left', 'stand_pin_1'),
])
def test_coupon_socket_frame_matches_rendered_trophy_after_print_rotation(orientation, host, anchor, tmp_path):
    trophy = (EXAMPLE / 'football_trophy.scad').read_text()
    scene = json.loads((EXAMPLE / 'scene.json').read_text())
    obj = next(o for o in scene['objects'] if o['id'] == host)
    actual = rig.render(trophy, obj['source']['defines']['part'], tmp_path / 'trophy', header='')
    code = (EXAMPLE / 'coupon.scad').read_text().replace('orientation = "up";', f'orientation = "{orientation}";')
    sample = rig.render(code, 'socket', tmp_path / 'coupon', header='', sources={'football_trophy.scad': trophy})
    expected = rig.rot(obj['print']['rotate']) @ rig.rot(actual['anchors'][anchor][1])
    measured = rig.rot(sample['anchors']['socket_1'][1])
    np.testing.assert_allclose(measured, expected, atol=1e-6)
    if orientation == 'sloped':
        assert np.degrees(np.arcsin(abs(measured[2, 2]))) == pytest.approx(55)


@pytest.mark.parametrize('variant,version', [(0, 'old'), (2, 'new')])
def test_sloped_coupon_has_the_trophys_curved_mouth_and_clearance_cut(variant, version, trophies, tmp_path):
    from manifold3d import Manifold
    from clay_py.mechanics_world import load_solid

    project = trophies['work'] / ('zt_control' if version == 'old' else 'zt_revised')
    trophy = (project / 'football_trophy.scad').read_text()
    actual = rig.render(trophy, 'ball_left', tmp_path / 'trophy', header='')
    code = (EXAMPLE / 'coupon.scad').read_text().replace('orientation = "up";', 'orientation = "sloped";')
    code = code.replace('variant = 2;', f'variant = {variant};')
    sample = rig.render(code, 'socket', tmp_path / 'coupon', header='', sources={'football_trophy.scad': trophy})
    scene = json.loads((EXAMPLE / 'scene.json').read_text())
    obj = next(o for o in scene['objects'] if o['id'] == 'ball_left')
    at = sample['anchors']['socket_1'][0]
    original_at = actual['anchors']['stand_pin_1'][0]
    transform = rig.matrix(translate=at) @ rig.matrix(rotate=obj['print']['rotate']) @ rig.matrix(translate=-np.asarray(original_at))
    expected = load_solid(str(actual['stl']))[0].transform(transform[:3])
    measured = load_solid(str(sample['stl']))[0]
    # Isolate the mouth above the unrelated ball-half sockets; anchor echoes are rounded.
    mouth = Manifold.cube([16, 12, 8]).translate([0, 0, at[2] - 4])
    expected, measured = expected ^ mouth, measured ^ mouth
    assert expected.volume() > 0
    assert (expected - measured).volume() + (measured - expected).volume() < .01


def test_snap_uncertainty_cannot_be_narrowed_by_a_slip_coupon():
    fit = {'slop': .01, 'source': 'measured'}
    assert flex.snap_tolerance([0, 1, 0], [0, 0, 1], fit, {}) == .2
    assert flex.snap_tolerance([0, 0, 1], [0, 0, 1], fit, {'line_width_mm': .2}) == .2
    assert flex.snap_tolerance([0, 1, 0], [0, 0, 1], None, {'line_width_mm': .8}) == .4
    assert flex.snap_tolerance([0, 1, 0], [0, 0, 1], {'slop': .3, 'source': 'measured'}, {}) == .3


def test_zero_friction_and_disappearing_catch_are_not_self_lock_proof():
    assert flex.self_lock_deg(0) == 90
    assert flex.hold_force(0, .25, 90) == 0
    assert flex.hold_force(2, 0, 45) == pytest.approx(2)
    assert flex.hold_force(2, 0, None) is None


def test_regenerated_catalog_preserves_matte_material(tmp_path):
    import runpy
    source = rig.REPO / 'priv/hardware'
    for name in ['build_index.py', 'bambu_store.json']:
        (tmp_path / name).write_bytes((source / name).read_bytes())
    runpy.run_path(str(tmp_path / 'build_index.py'), run_name='__main__')
    generated = json.loads((tmp_path / 'index.json').read_text())
    catalog = json.loads((source / 'index.json').read_text())
    assert generated == catalog
    assert flex.material_of(generated['materials'], 'pla_matte')['mu_low'] == 0


@pytest.mark.parametrize('case', ['lost_overlap', 'missing_return'])
def test_measured_locking_hooks_cannot_certify_lost_overlap_or_missing_return(case):
    from types import SimpleNamespace
    from clay_py.mechanics_catch import engage
    from clay_py.mechanics_common import LIMITS, joints_of
    from clay_py.mechanics_world import load_bodies

    fixtures = rig.REPO / 'py/tests/fixtures/compliant'
    scene = json.loads((fixtures / 'specs.json').read_text())['f3_lid_two_hooks']
    scene['bodies'] = [{**b, 'stl': str(fixtures / b['stl'])} for b in scene['bodies']]
    materials = json.loads((rig.REPO / 'priv/hardware/index.json').read_text())['materials']
    bodies = load_bodies(scene, {})
    joints = joints_of(scene)
    engagement = engage(joints[0], bodies, LIMITS, None, joints, materials)
    assert engagement['ok'] and len(engagement['catches']) == 2
    assert all(c['return_deg'] >= flex.self_lock_deg(materials['pla']['mu_low']) for c in engagement['catches'])
    limits = {**LIMITS, 'line_width_mm': 1.2 if case == 'lost_overlap' else .4}
    if case == 'missing_return':
        # Keep the measured catches; simulate a missing angle in their serialized result.
        for c in engagement['catches']:
            c.pop('return_deg')
    groups = [SimpleNamespace(objects=[b.id], ground=False, centroid=[0, 0, 0]) for b in bodies.values()]
    numbers, issues = flex.flex_checks(groups, bodies, joints, materials, limits, [engagement])
    row = numbers[joints[0]['id']]
    codes = {i['code'] for i in issues}
    assert row['measured'] and 'permanent_catch' not in codes
    if case == 'lost_overlap':
        assert row['loose_interference_mm'] == 0 and row['hold_n'] == 0
        assert 'weak_hold' in codes
    else:
        assert row['hold_n'] is None and 'hold_unmeasured' in codes
