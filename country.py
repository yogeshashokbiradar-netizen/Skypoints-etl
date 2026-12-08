"""Country alias normalisation (mirrors CORE.DIM_COUNTRY)."""
from __future__ import annotations

import csv
from pathlib import Path
from typing import Optional

DEFAULT_DIM = Path(__file__).resolve().parents[2] / "data" / "country_dim.csv"


def load_country_dim(path: Path = DEFAULT_DIM) -> dict[str, tuple[str, str]]:
    """alias -> (country_code, table_name)"""
    with open(path, newline="") as f:
        return {r["alias"].upper(): (r["country_code"], r["table_name"]) for r in csv.DictReader(f)}


def normalise_country(raw: Optional[str], dim: dict[str, tuple[str, str]]) -> Optional[str]:
    if not raw:
        return None
    hit = dim.get(raw.strip().upper())
    return hit[0] if hit else None


def table_for(code: str, dim: dict[str, tuple[str, str]]) -> str:
    for c, t in dim.values():
        if c == code:
            return t
    raise KeyError(code)
