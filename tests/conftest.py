import sys
from pathlib import Path
import pytest

SRC_DIR = Path(__file__).resolve().parent.parent / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))


@pytest.fixture(autouse=True)
def _default_pipeline_env(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("QUARANTINE_CONTAINER", "quarantine")
    monkeypatch.setenv("CURATED_CONTAINER", "curated")
    monkeypatch.setenv("REJECTED_CONTAINER", "rejected")
    monkeypatch.setenv("DATA_STORAGE_BLOB_ENDPOINT", "https://example.blob.core.windows.net")
    monkeypatch.setenv(
        "DOCUMENT_INTELLIGENCE_ENDPOINT",
        "https://docintel-example.cognitiveservices.azure.com/",
    )
