"""
Stand-in for runnerd: ``build`` makes the config's slots, and ``run`` runs until it is stopped.

``build`` treats a slot that exists as the real one does: without ``--force`` it counts as built, whether or not it has
its snapshot. ``run`` drains on a SIGTERM: it ends once the host has no file ``/world/draining``.
"""

import json
import re
import shutil
import signal
import sys
import time
from pathlib import Path
from typing import List, NoReturn


class StandIn:
    """
    One call of runnerd.

    :param arguments: The arguments of the call: ``build`` or ``run``, then the options.
    """

    WORLD = Path("/world")

    def __init__(self, arguments: List[str]) -> None:
        self._arguments = arguments
        self._call = "runnerd.py " + " ".join(arguments)

    def build(self) -> int:
        """
        Makes the slots. Made to fail, it fails as a real build may: the first slot is built, and the second one is
        left half-made.

        :return: The exit code.
        """
        config = json.loads(Path(self._arguments[self._arguments.index("--config") + 1]).read_text(encoding="utf-8"))
        rules = (self.WORLD / "fail").read_text(encoding="utf-8").split("\n")
        fails = any(re.search(rule, self._call) for rule in rules if rule)
        for number in range(1, config["slots"] + 1):
            slot = self.WORLD / "vms" / f"{config['host']}-{number}"
            if slot.exists():
                if "--force" not in self._arguments:
                    print(f"[{slot.name}] exists; --force rebuilds it")
                    continue
                shutil.rmtree(slot)
            slot.mkdir()
            if fails and number == 2:
                print(f"stand-in: {self._call}: made to fail at {slot.name}")
                return 1
            (slot / "clean").touch()
        return 0

    def main(self) -> int:
        """
        Writes the call down, and does what it asks for.

        :return: The exit code.
        """
        with (self.WORLD / "actions").open("a", encoding="utf-8") as actions:
            actions.write(self._call + "\n")
        if self._arguments[0] == "run":
            self.run()
        return self.build()

    def run(self) -> NoReturn:
        """Runs until it is stopped."""
        signal.signal(signal.SIGTERM, self._drain)
        while True:
            time.sleep(3600)

    def _drain(self, *_: object) -> NoReturn:
        """
        Ends as a SIGTERM's handler, once the test lets it.

        :raises SystemExit: always, with 0.
        """
        while (self.WORLD / "draining").exists():
            time.sleep(0.2)
        sys.exit(0)


if __name__ == "__main__":
    sys.exit(StandIn(sys.argv[1:]).main())
