import pytest

from app.config.config import Settings


def production(**changes):
    return Settings(
        app_env="production", openai_api_key="test", huggingface_token="test", **changes
    ).validate()


def test_production_allows_built_in_accounts():
    assert production(auth_mode="sqlite").auth_mode == "sqlite"


def test_production_allows_jwt_with_a_long_secret():
    assert production(auth_mode="jwt", jwt_secret="x" * 32).auth_mode == "jwt"


def test_production_rejects_no_login_mode():
    with pytest.raises(ValueError, match="local mode has no login"):
        production(auth_mode="local")
