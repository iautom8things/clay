import os
import sys

# The host puts plugins/sdk on PYTHONPATH (docs/PLUGINS.md 2.2); tests do the same, and add
# py/tests for the procedural figure. The plugin's own folder stays off the path: split has a
# picture.py too, and test_curve_split.py loads this plugin's by file.
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", "..", "..", "py", "tests"))
sys.path.insert(0, os.path.join(here, "..", "..", "sdk"))
