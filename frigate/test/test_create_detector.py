"""Tests for create_detector when some detector plugins failed to import."""

import unittest
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

from frigate import detectors
from frigate.detectors.detector_types import StrEnum


class TestCreateDetectorWithoutCpuPlugin(unittest.TestCase):
    def test_other_detectors_work_without_the_cpu_plugin(self) -> None:
        # no TFLite runtime, so the cpu plugin did not import
        enum_without_cpu = StrEnum("DetectorTypeEnum", {"openvino": "openvino"})
        api = MagicMock()

        with (
            patch.object(detectors, "DetectorTypeEnum", enum_without_cpu),
            patch.object(detectors, "api_types", {"openvino": api}),
        ):
            config = SimpleNamespace(type="openvino")
            result = detectors.create_detector(config)

        api.assert_called_once_with(config)
        self.assertIs(result, api.return_value)


if __name__ == "__main__":
    unittest.main()
