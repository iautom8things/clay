import os
import sys

# The host puts plugins/sdk on PYTHONPATH (docs/PLUGINS.md 2.2), and Python puts
# the entry point's folder on the path; tests do both.
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", "..", "sdk"))
sys.path.insert(0, os.path.join(here, ".."))
