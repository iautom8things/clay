import os
import sys

# The host puts plugins/sdk on PYTHONPATH (docs/PLUGINS.md 2.2); tests do the same, and add the
# plugin's own folder, which Python puts first when it runs main.py.
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", "..", "sdk"))
sys.path.insert(0, os.path.join(here, ".."))
