"""Tests for the stand-in used when no TFLite runtime is installed."""

import unittest

from frigate.util.tflite import MissingTFLiteInterpreter


class TestMissingTFLiteInterpreter(unittest.TestCase):
    def test_constructing_raises_module_not_found(self) -> None:
        with self.assertRaisesRegex(ModuleNotFoundError, "tflite_runtime"):
            MissingTFLiteInterpreter(model_path="/model.tflite", num_threads=2)


if __name__ == "__main__":
    unittest.main()
