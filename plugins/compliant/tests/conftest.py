import os
import sys

# The host puts plugins/sdk on PYTHONPATH (docs/PLUGINS.md 2.2); tests do the same.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "sdk"))
# The rig that renders the guide's snippets and runs the mechanics check on them.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
