"""Lightweight mode keeps existing models without invoking inference."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import component_manager


class ModelModeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vl-mode-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.registry = component_manager.REGISTRY
        component_manager.REGISTRY = Path(__file__).resolve().parents[2] / 'Resources/SemanticModel/component-catalog.json'
        self.addCleanup(setattr, component_manager, 'REGISTRY', self.registry)
        self.components = component_manager.Components(self.root)

    def test_fresh_install_is_lightweight_and_switches_without_deleting_data(self):
        self.assertFalse(self.components.visual_enabled())
        self.assertEqual(self.components.selected(), 'vision')
        self.components.set_enabled(True, self.root)
        self.assertTrue(self.components.visual_enabled())
        self.components.set_enabled(False, self.root)
        self.assertFalse(self.components.visual_enabled())
        self.assertEqual(self.components.selected(), 'vision')
        self.components.set_enabled(True, self.root)
        self.assertTrue(self.components.visual_enabled())

    def test_previous_explicit_selection_remains_enabled(self):
        self.components.selection.write_text(json.dumps({'id': 'vision'}))
        self.assertTrue(self.components.visual_enabled())

    def test_enabling_missing_model_preserves_disabled_state(self):
        self.components.selection.write_text(json.dumps({'id': component_manager.MODEL_ID, 'enabled': False}))
        with self.assertRaisesRegex(ValueError, '先安装'):
            self.components.set_enabled(True, self.root)
        self.assertFalse(self.components.visual_enabled())
        self.assertEqual(self.components.selected(), component_manager.MODEL_ID)


if __name__ == '__main__':
    unittest.main()
