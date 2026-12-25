import os
import tempfile

import pytest

from photopicker import models, netguard

# Test không được đụng vào bộ nhớ đệm thật của người dùng.
models.HOME = __import__("pathlib").Path(tempfile.mkdtemp(prefix="photopicker-test-"))
netguard.install()


@pytest.fixture(autouse=True, scope="session")
def _require_models_on_ci():
    """Trên CI, thiếu model là lỗi chứ không được lặng lẽ bỏ qua test."""
    if os.environ.get("CI"):
        assert all((models.MODEL_DIR / m).exists() for m in {**models.MODELS, **models.PEOPLE_MODELS})
