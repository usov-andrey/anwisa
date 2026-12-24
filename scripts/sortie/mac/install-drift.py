#!/usr/bin/env python3
"""Compatibility entry point until O14 part 14; implementation lives in scripts/anwisa."""
from pathlib import Path
import runpy

if __name__ == '__main__':
    runpy.run_path(str(Path(__file__).resolve().parents[2] / 'anwisa' / 'mac/install-drift.py'), run_name='__main__')
