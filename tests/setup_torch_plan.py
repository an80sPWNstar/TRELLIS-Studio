"""Linux PyTorch plan selection and per-plan CUDA builds; stdlib only, no install and no GPU."""
from contextlib import ExitStack, redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest import TestCase, main
from unittest.mock import MagicMock, patch
import importlib.util
import io
import json
import os
import sys

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('studio_setup', ROOT / 'installer/setup.py')
setup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup)
import gpu_runtime

NEW_PLAN = 'torch213-cu130-linux'
DEFAULT_PLAN_ID = 'torch28-cu128-linux'
ENGINE_SETUP = (
    b"from setuptools import setup\n"
    b"import os\n"
    b"flags = [\n"
    b"    '-std=c++17',\n"
    b"    '-gencode=arch=compute_61,code=sm_61',\n"
    b"    '-gencode=arch=compute_75,code=sm_75',\n"
    b"]\n"
    b"os.environ['TORCH_CUDA_ARCH_LIST'] = '6.1;7.5;8.6;8.9;9.0'\n"
)
CHECKOUT_SETUP = (
    b"from setuptools import setup\n"
    b"flags = [\n"
    b"    '-std=c++17',\n"
    b"    '-gencode=arch=compute_61,code=sm_61',\n"
    b"]\n"
)
PATCHED = {
    'cxx_standard': '20',
    'drop_pascal': True,
    'build_extensions': [
        {'name': 'cumesh', 'git': 'x', 'commit': 'y'},
        {'name': 'o_voxel', 'path': 'engine/o-voxel'},
    ],
}
DEFAULT = {'build_extensions': PATCHED['build_extensions']}


def fake_checkout(git, commit, dest):
    """Stands in for pinned_checkout: a fresh checkout of the pinned source."""
    Path(dest).mkdir(parents=True, exist_ok=True)
    (Path(dest) / 'setup.py').write_bytes(CHECKOUT_SETUP)


def run_build(root, plan, plan_id):
    """Run build_linux_extensions with every external step mocked; return the pip mock."""
    run = MagicMock()
    with ExitStack() as stack:
        stack.enter_context(patch.dict(os.environ, {'CUDA_HOME': str(root / 'cuda'), 'TORCH_CUDA_ARCH_LIST': '6.1;7.5;8.6'}))
        stack.enter_context(patch.object(setup, 'ROOT', root))
        stack.enter_context(patch.object(setup, 'run', run))
        stack.enter_context(patch.object(setup, 'select_gpu', MagicMock()))
        stack.enter_context(patch.object(setup.subprocess, 'check_output', return_value='12.0\n'))
        stack.enter_context(patch.object(setup, 'pinned_checkout', side_effect=fake_checkout))
        stack.enter_context(redirect_stdout(io.StringIO()))
        setup.build_linux_extensions(Path('uv'), Path('python'), plan, plan_id)
    return run


class PlanSelectionTests(TestCase):
    def setUp(self):
        temp = TemporaryDirectory(prefix='torch-plan-select-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'installer').mkdir()
        (self.root / 'installer/gpu-runtime-profiles.json').write_bytes((ROOT / 'installer/gpu-runtime-profiles.json').read_bytes())
        environment = patch.dict(os.environ)
        environment.start()
        self.addCleanup(environment.stop)
        os.environ.pop('TRELLIS_TORCH_PLAN', None)

    def select(self, capability='12.0', driver='580.95'):
        # Plan selection is Linux-only for these plans; the Windows check reads os.name at call time.
        with patch.object(gpu_runtime.os, 'name', 'posix'):
            return gpu_runtime.windows_package_plan(capability, driver, self.root)

    def test_environment_selects_new_plan(self):
        os.environ['TRELLIS_TORCH_PLAN'] = NEW_PLAN
        profile, plan_id, plan = self.select()
        self.assertEqual((profile, plan_id), ('blackwell', NEW_PLAN))
        self.assertEqual(plan['cxx_standard'], '20')

    def test_default_returns_standard_linux_plan(self):
        os.environ['TRELLIS_TORCH_PLAN'] = 'default'
        self.assertEqual(self.select()[1], DEFAULT_PLAN_ID)

    def test_saved_plan_used_when_environment_unset(self):
        (self.root / 'config').mkdir()
        (self.root / 'config/runtime.json').write_text(json.dumps({'torch_plan': NEW_PLAN}), encoding='utf-8')
        self.assertEqual(self.select()[1], NEW_PLAN)

    def test_environment_overrides_saved_plan(self):
        (self.root / 'config').mkdir()
        (self.root / 'config/runtime.json').write_text(json.dumps({'torch_plan': NEW_PLAN}), encoding='utf-8')
        os.environ['TRELLIS_TORCH_PLAN'] = 'default'
        self.assertEqual(self.select()[1], DEFAULT_PLAN_ID)

    def test_unknown_plan_raises(self):
        os.environ['TRELLIS_TORCH_PLAN'] = 'torch999-linux'
        with self.assertRaisesRegex(RuntimeError, 'Unknown'):
            self.select()

    def test_new_plan_refuses_pascal(self):
        os.environ['TRELLIS_TORCH_PLAN'] = NEW_PLAN
        with self.assertRaisesRegex(RuntimeError, 'does not support CUDA capability 6.1'):
            self.select('6.1', '580.95')

    def test_unlisted_capability_raises_clear_error(self):
        os.environ['TRELLIS_TORCH_PLAN'] = NEW_PLAN
        with self.assertRaisesRegex(RuntimeError, 'No Linux GPU package plan for CUDA capability 9.0'):
            self.select('9.0', '580.95')

    def test_new_plan_refuses_old_driver(self):
        os.environ['TRELLIS_TORCH_PLAN'] = NEW_PLAN
        with self.assertRaisesRegex(RuntimeError, 'Update'):
            self.select('12.0', '570.10')


class PerPlanBuildTests(TestCase):
    def setUp(self):
        temp = TemporaryDirectory(prefix='torch-plan-build-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'engine/o-voxel').mkdir(parents=True)
        (self.root / 'engine/o-voxel/setup.py').write_bytes(ENGINE_SETUP)
        (self.root / 'cuda/bin').mkdir(parents=True)
        (self.root / 'cuda/bin/nvcc').write_bytes(b'')

    def engine_setup(self):
        return (self.root / 'engine/o-voxel/setup.py').read_bytes()

    def test_patched_plan_builds_copies(self):
        run = run_build(self.root, PATCHED, NEW_PLAN)
        self.assertEqual(self.engine_setup(), ENGINE_SETUP)
        build_dir = self.root / '.build' / NEW_PLAN
        o_voxel = (build_dir / 'o_voxel/setup.py').read_text(encoding='utf-8')
        self.assertIn('c++20', o_voxel)
        self.assertNotIn('compute_61', o_voxel)
        self.assertIn('compute_75', o_voxel)
        self.assertNotIn("'6.1;", o_voxel)
        self.assertIn("'7.5;8.6;8.9;9.0'", o_voxel)
        self.assertIn('c++20', (build_dir / 'cumesh/setup.py').read_text(encoding='utf-8'))
        last_source = Path(run.call_args_list[-1].args[-1])
        self.assertEqual(run.call_args_list[-1].args[-2], 'o_voxel')
        self.assertTrue(last_source.resolve().is_relative_to(build_dir.resolve()))

    def test_default_plan_builds_engine_in_place(self):
        run = run_build(self.root, DEFAULT, DEFAULT_PLAN_ID)
        self.assertEqual(self.engine_setup(), ENGINE_SETUP)
        self.assertFalse((self.root / '.build' / DEFAULT_PLAN_ID).exists())
        self.assertEqual(Path(run.call_args_list[-1].args[-1]).resolve(), (self.root / 'engine/o-voxel').resolve())

    def test_switching_back_leaves_engine_source_unchanged(self):
        run_build(self.root, PATCHED, NEW_PLAN)
        run = run_build(self.root, DEFAULT, DEFAULT_PLAN_ID)
        self.assertEqual(self.engine_setup(), ENGINE_SETUP)
        self.assertEqual(Path(run.call_args_list[-1].args[-1]).resolve(), (self.root / 'engine/o-voxel').resolve())


class SavedPlanTests(TestCase):
    def run_saved_plan(self, plan_id, environment, initial_config=None):
        """Run setup.main() with the saved-plan step real and every external step mocked; return the saved runtime.json."""
        with TemporaryDirectory(prefix='saved-plan-setup-') as directory:
            root = Path(directory)
            (root / 'installer').mkdir()
            (root / 'installer/gpu-runtime-profiles.json').write_bytes((ROOT / 'installer/gpu-runtime-profiles.json').read_bytes())
            if initial_config is not None:
                (root / 'config').mkdir()
                (root / 'config/runtime.json').write_text(json.dumps(initial_config), encoding='utf-8')
            uv = root / 'uv'
            uv.write_bytes(b'')
            mocks = {
                'detect_windows_package_plan': MagicMock(return_value=('blackwell', plan_id, {})),
                'source': MagicMock(),
                'ensure_venvs': MagicMock(return_value=root / 'python'),
                'install_native_packages': MagicMock(),
                'run': MagicMock(),
                'ensure_web': MagicMock(),
                'download_assets': MagicMock(),
                'verify': MagicMock(),
                'record_workshop': MagicMock(),
                'install_rig': MagicMock(),
                'bundled_web': MagicMock(return_value=True),
            }
            for name in ('select_gpu', 'forward_gpu_to_wsl'):
                if hasattr(setup, name):
                    mocks[name] = MagicMock()
            argv = ['setup.py', '--uv', str(uv), '--accept-dinov3-license', '--skip-rig']
            with ExitStack() as stack:
                stack.enter_context(patch.dict(os.environ))
                os.environ.pop('TRELLIS_TORCH_PLAN', None)
                stack.enter_context(patch.dict(os.environ, environment))
                stack.enter_context(patch.dict(sys.modules, {'studio_import': SimpleNamespace(find_blender=lambda: '/blender')}))
                stack.enter_context(patch.object(sys, 'argv', argv))
                stack.enter_context(patch.object(setup, 'ROOT', root))
                stack.enter_context(patch.object(setup.shutil, 'disk_usage', return_value=SimpleNamespace(free=10**15)))
                for name, mock in mocks.items():
                    stack.enter_context(patch.object(setup, name, mock))
                stack.enter_context(redirect_stdout(io.StringIO()))
                setup.main()
            return json.loads((root / 'config/runtime.json').read_text(encoding='utf-8'))

    def test_environment_plan_is_saved(self):
        saved = self.run_saved_plan(NEW_PLAN, {'TRELLIS_TORCH_PLAN': NEW_PLAN})
        self.assertEqual(saved['torch_plan'], NEW_PLAN)

    def test_default_environment_forgets_saved_plan(self):
        saved = self.run_saved_plan(DEFAULT_PLAN_ID, {'TRELLIS_TORCH_PLAN': 'default'}, {'torch_plan': NEW_PLAN, 'keep': 1})
        self.assertNotIn('torch_plan', saved)
        self.assertEqual(saved['keep'], 1)

    def test_unset_environment_leaves_saved_plan_alone(self):
        initial = {'torch_plan': NEW_PLAN}
        saved = self.run_saved_plan(NEW_PLAN, {}, initial)
        self.assertEqual(saved, initial)


if __name__ == '__main__':
    main()
