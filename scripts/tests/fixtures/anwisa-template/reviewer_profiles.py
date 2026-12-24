"""Repository names and inputs for offline reviewer and install fixtures."""
from pathlib import Path

INPUTS = Path(__file__).resolve().with_name('repository-inputs')
SUPPLIER = 'example-org/supplier'
PREVIEW = 'example-org/preview'
REPOS = {name: 'example-org/' + name for name in ('game-a', 'game-b')}
