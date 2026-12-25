"""
Stand-in for runnerd: ``build`` makes the config's slots, and ``run`` runs until it is stopped.

``build`` treats a slot that exists as the real one does: without ``--force`` it counts as built, whether or not it has
its snapshot.
"""

import json
import re
import shutil
import sys
import time
from pathlib import Path

WORLD = Path("/world")


def main() -> int:
    """
    :return: The exit code.
    """
    call = "runnerd.py " + " ".join(sys.argv[1:])
    with (WORLD / "actions").open("a", encoding="utf-8") as actions:
        actions.write(call + "\n")
    config = json.loads(Path(sys.argv[sys.argv.index("--config") + 1]).read_text(encoding="utf-8"))
    if sys.argv[1] == "run":
        while True:
            time.sleep(3600)

    # Made to fail, the build fails as a real one may: the first slot is built, the second one is left half-made.
    fails = any(re.search(rule, call) for rule in (WORLD / "fail").read_text(encoding="utf-8").split("\n") if rule)
    for number in range(1, config["slots"] + 1):
        slot = WORLD / "vms" / f"{config['host']}-{number}"
        if slot.exists():
            if "--force" not in sys.argv:
                print(f"[{slot.name}] exists; --force rebuilds it")
                continue
            shutil.rmtree(slot)
        slot.mkdir()
        if fails and number == 2:
            print(f"stand-in: {call}: made to fail at {slot.name}")
            return 1
        (slot / "clean").touch()
    return 0


if __name__ == "__main__":
    sys.exit(main())
