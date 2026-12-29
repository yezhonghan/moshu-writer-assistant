import os
from pathlib import Path
import sys

if getattr(sys, "frozen", False):
    _exe_dir = Path(sys.executable).resolve().parent
    _shared_backend = _exe_dir.parent.parent / "backend"
    if (_shared_backend / "data").exists():
        BASE_DIR = _shared_backend
    else:
        BASE_DIR = _exe_dir
else:
    BASE_DIR = Path(__file__).resolve().parent.parent

_env_data_dir = os.environ.get("MOSHU_DATA_DIR", "").strip()
DATA_DIR = Path(_env_data_dir).resolve() if _env_data_dir else (BASE_DIR / "data")
PROJECTS_DIR = DATA_DIR / "projects"
DB_PATH = DATA_DIR / "writer_assistant.db"

DATA_DIR.mkdir(parents=True, exist_ok=True)
PROJECTS_DIR.mkdir(parents=True, exist_ok=True)

DEFAULT_SETTINGS = {
    "llm_base_url": "https://api.deepseek.com/v1",
    "llm_api_key": "",
    "llm_model": "deepseek-chat",
    "architect_llm_base_url": "",
    "architect_llm_api_key": "",
    "architect_llm_model": "",
    "fast_llm_base_url": "",
    "fast_llm_api_key": "",
    "fast_llm_model": "",
    "embedding_mode": "local_hybrid",  # "api" | "local_hybrid"
    "embedding_base_url": "https://api.openai.com/v1",
    "embedding_api_key": "",
    "embedding_model": "text-embedding-3-small",
    "compliance_enabled": "true",
    "outbound_mode": "all",
    "outbound_domains": "",
    "outbound_rate_limit": "20",
    "outbound_strip_cookies": "true",
    "web_search_enabled": "false",
    "web_search_provider": "auto",  # "auto" | "dashscope" | "deepseek" | "off"
    "web_search_max_results": "5",
}
