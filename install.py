#!/usr/bin/env python3
"""Install this extension: the notification hook scripts, into the Claude
home's hooks directory.

The configuration below states what gets installed; the engine lives in the
vendored extension-installer submodule. See ARCHITECTURE.md there. The two
hook scripts source notify-common.sh from the lib directory beside them, so
the three entries install under the same hooks/ directory. Claude Code
fires a hook only after the matching entry is registered in a settings
file — see "Registering the hooks" in README.md for the block to paste.
"""

from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent / "vendor" / "extension-installer"))
import installer

HOOKS = ".claude/hooks"

CONFIG = {
    "name": "notify",
    "entries": [
        {"kind": "hook", "source": f"{HOOKS}/on-stop.sh", "name": "on-stop.sh"},
        {"kind": "hook", "source": f"{HOOKS}/on-notification.sh", "name": "on-notification.sh"},
        {"kind": "hook", "source": f"{HOOKS}/lib", "name": "lib"},
    ],
}

raise SystemExit(installer.main(extension_root=Path(__file__).resolve().parent, config=CONFIG))
