"""Stand-in for the TFLite interpreter where no TFLite runtime is installed."""

from typing import Any


class MissingTFLiteInterpreter:
    """Raise a clear error when a TFLite model is loaded without a runtime.

    tflite_runtime and ai_edge_litert have no build for some platforms (for
    example FreeBSD). Modules that use TFLite fall back to this class at import,
    so Frigate starts there and only the features that need TFLite fail.
    """

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        raise ModuleNotFoundError(
            "This feature needs tflite_runtime or ai_edge_litert, and neither "
            "is installed"
        )
