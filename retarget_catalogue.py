"""Authored humanoid animation catalogue and bundled source metadata."""
from pathlib import Path
import json
import os
ROOT=Path(__file__).resolve().parent
ANIMATIONS=json.loads((ROOT/'animations/library.json').read_text(encoding='utf-8'))
if os.name!='nt':
    # library.json stores Windows separators; Linux paths need forward slashes.
    for animation in ANIMATIONS:animation['source_model']=animation['source_model'].replace('\\','/')
BY_ID={a['id']:a for a in ANIMATIONS}
