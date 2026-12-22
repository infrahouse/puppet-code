"""
Tests of ``runnerd-drain.sh``, the script that drains a runnerd host when its Auto Scaling group ends it.

The script runs as it ships, except that the four programs it calls are found on ``PATH``, where the stand-ins in
``bin/`` come first. They share a world: a directory with a clock that only ``sleep`` moves, the lifecycle state the
instance metadata gives from each second on, and runnerd's state. So a drain of an hour takes seconds, and every call
has its second.
"""

import re
import signal
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional

import pytest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
TREES = [
    "modules/profile",
    "environments/development/modules/profile",
    "environments/sandbox/modules/profile",
]
PROGRAMS = ["/usr/bin/curl", "/usr/bin/systemctl", "/usr/local/bin/aws", "/bin/sleep"]
HEARTBEAT = "record-lifecycle-action-heartbeat"
COMPLETE = "complete-lifecycle-action"
POLL_SECONDS = 10


@dataclass
class Call:
    """
    One call of a stand-in.

    :param second: The world's clock at the call.
    :param program: The program's name.
    :param args: Its arguments. For ``systemctl``, the last one says whether the marker was there: ``marker`` or
        ``no-marker``.
    """

    second: int
    program: str
    args: List[str]

    def option(self, name: str) -> Optional[str]:
        """
        :param name: An option, with its dashes.
        :return: The option's value, or None if the call doesn't have it.
        """
        return self.args[self.args.index(name) + 1] if name in self.args else None


class World:
    """
    A host for the script to run on.

    :param path: An empty directory to keep the world in.
    :param tree: The profile module whose copy of the script runs, relative to the repository.
    """

    ENVIRONMENT = {
        "AWS_REGION": "us-west-2",
        "ASG_NAME": "a pool's group",
        "LIFECYCLE_HOOK_NAME": "drain",
        "INSTANCE_ID": "i-0123456789abcdef0",
    }

    def __init__(self, path: Path, tree: str):
        self._path = path
        self.marker = path / "state" / "terminating"
        self.marker.parent.mkdir()
        self.output = ""
        self.source = (ROOT / tree / "files/runnerd_host/runnerd-drain.sh").read_text()
        script = self.source
        for program in PROGRAMS:
            assert program in script
            script = script.replace(program, program.rsplit("/", maxsplit=1)[-1])
        self._write("script", script)
        self._write("calls", "")
        self.set(
            clock=0,
            end=7200,
            lifecycle="0 InService",
            runnerd="active",
            drain_seconds=0,
            stopped_state="inactive",
            lost_stops=0,
            fail_stop=0,
            signal="999999 none",
        )
        self._write(f"fail_{HEARTBEAT}", "0\n")
        self._write(f"fail_{COMPLETE}", "0\n")

    @property
    def calls(self) -> List[Call]:
        """Every call of a stand-in but ``sleep``, in order."""
        lines = [line.split("\t") for line in (self._path / "calls").read_text().splitlines()]
        return [Call(int(second), program, args) for second, program, *args in lines]

    @property
    def stops(self) -> List[Call]:
        """The calls that stop runnerd."""
        return [call for call in self.calls if call.program == "systemctl" and call.args[0] != "is-active"]

    def aws(self, subcommand: Optional[str] = None) -> List[Call]:
        """
        :param subcommand: Only this subcommand's calls.
        :return: The calls of the AWS CLI.
        """
        return [call for call in self.calls if call.program == "aws" and subcommand in (None, call.args[1])]

    def fail(self, subcommand: str, times: int) -> None:
        """
        :param subcommand: The AWS CLI's subcommand that fails.
        :param times: How many times it fails before it works.
        """
        self._write(f"fail_{subcommand}", f"{times}\n")

    def run(self) -> int:
        """
        Run the script until it exits, or until the world's end.

        :return: Its exit code, ``-signal.SIGKILL`` at the world's end.
        """
        result = subprocess.run(
            ["/bin/bash", str(self._path / "script")],
            env={
                "PATH": f"{HERE / 'bin'}:/usr/bin:/bin",
                "WORLD": str(self._path),
                "TERMINATING_MARKER": str(self.marker),
                **self.ENVIRONMENT,
            },
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
            check=False,
        )
        self.output += result.stdout
        return result.returncode

    def set(self, **values: object) -> None:
        """
        :param values: What to change in the world: a file's name and its content.
        """
        for name, value in values.items():
            self._write(name, f"{value}\n")

    def _write(self, name: str, content: str) -> None:
        (self._path / name).write_text(content)


@pytest.fixture(name="world", params=TREES)
def fixture_world(request: pytest.FixtureRequest, tmp_path: Path) -> World:
    """A world for each of the three copies of the script."""
    return World(tmp_path, request.param)


def assert_drained(world: World, completed_at: int) -> None:
    """
    Check the order that every drain ends in: a last completion that worked, and nothing after it.

    :param world: The world after the script's exit.
    :param completed_at: The second of the last completion.
    """
    last = world.calls[-1]
    assert last.args[:2] == ["autoscaling", COMPLETE]
    assert last.option("--lifecycle-action-result") == "CONTINUE"
    assert last.second == completed_at


def test_programs_by_full_path(world: World) -> None:
    """The script calls each program by its full path, everywhere."""
    code = "\n".join(line for line in world.source.splitlines() if not line.lstrip().startswith("#"))
    for program in PROGRAMS:
        name = program.rsplit("/", maxsplit=1)[-1]
        calls = re.findall(rf"(?:^|[\s(])((?:/[\w/]+/)?{name}) (?=[\"a-z-])", code, flags=re.MULTILINE)
        assert calls and set(calls) == {program}


def test_in_service(world: World) -> None:
    """A host in service: no stop, no AWS call, no marker, and the script polls on, at least every 30 s."""
    assert world.run() == -signal.SIGKILL
    assert {call.program for call in world.calls} == {"curl"}
    assert not world.marker.exists()
    polls = sorted({call.second for call in world.calls})
    assert max(after - before for before, after in zip(polls, polls[1:])) <= 30
    assert world.output.count("target lifecycle state: InService") == 1


def test_drain(world: World) -> None:
    """A busy host: one stop, with the marker there, heartbeats at once and on time, one completion at the end."""
    world.set(lifecycle="0 InService\n60 Terminated", drain_seconds=3600)
    assert world.run() == 0

    assert [(call.second, call.args) for call in world.stops] == [
        (60, ["stop", "--no-block", "runnerd.service", "marker"])
    ]
    beats = [call.second for call in world.aws(HEARTBEAT)]
    assert beats[0] == 60
    assert max(after - before for before, after in zip(beats, beats[1:] + [3660])) <= 600
    assert len(world.aws(COMPLETE)) == 1
    assert_drained(world, completed_at=3660)

    steps = [
        "target lifecycle state: Terminated",
        "stopping runnerd",
        "recorded a heartbeat",
        "completed the lifecycle",
    ]
    assert [world.output.index(step) for step in steps] == sorted(world.output.index(step) for step in steps)


@pytest.mark.parametrize("state", ["inactive", "failed"])
def test_runnerd_already_stopped(world: World, state: str) -> None:
    """With runnerd stopped already, the action completes at once. The marker still keeps runnerd down."""
    world.set(lifecycle="0 Terminated", runnerd=state)
    assert world.run() == 0
    assert not world.stops
    assert len(world.aws()) == 1
    assert_drained(world, completed_at=0)
    assert world.marker.exists()


def test_runnerd_fails_in_the_drain(world: World) -> None:
    """A runnerd that ends its drain with an error has ended it: the action completes."""
    world.set(lifecycle="0 Terminated", drain_seconds=100, stopped_state="failed")
    assert world.run() == 0
    assert_drained(world, completed_at=100)


def test_runnerd_between_restarts(world: World) -> None:
    """A runnerd that failed and waits for its Restart= is stopped too, or systemd would start it again."""
    world.set(lifecycle="0 Terminated", runnerd="activating")
    assert world.run() == 0
    assert len(world.stops) == 1
    assert_drained(world, completed_at=POLL_SECONDS)


def test_imds_error(world: World) -> None:
    """The instance metadata fails, then answers: logged once, polled on, and the end isn't missed."""
    world.set(lifecycle="0 InService\n20 ERROR\n500 Terminated", drain_seconds=30)
    assert world.run() == 0
    assert world.output.count("can't read the target lifecycle state") == 1
    assert "Connection timed out" in world.output
    assert world.stops[0].second == 500
    assert_drained(world, completed_at=530)


def test_heartbeat_error(world: World) -> None:
    """A heartbeat that fails is tried again at the next polls, and the next one is due after the one that worked."""
    world.set(lifecycle="0 Terminated", drain_seconds=400)
    world.fail(HEARTBEAT, times=2)
    assert world.run() == 0
    assert [call.second for call in world.aws(HEARTBEAT)] == [0, 10, 20, 320]
    assert world.output.count("can't record a heartbeat") == 2
    assert "Rate exceeded" in world.output
    assert_drained(world, completed_at=400)


def test_completion_error(world: World) -> None:
    """A completion that fails is tried again until it works, with no more heartbeats."""
    world.set(lifecycle="0 Terminated", drain_seconds=20)
    world.fail(COMPLETE, times=3)
    assert world.run() == 0
    assert [call.second for call in world.aws(COMPLETE)] == [20, 30, 40, 50]
    assert [call.second for call in world.aws(HEARTBEAT)] == [0]
    assert world.output.count("can't complete the lifecycle action") == 3
    assert_drained(world, completed_at=50)


def test_stop_error(world: World) -> None:
    """A stop that fails is tried again, under heartbeats."""
    world.set(lifecycle="0 Terminated", drain_seconds=50, fail_stop=2)
    assert world.run() == 0
    assert [call.second for call in world.stops] == [0, 10, 20]
    assert world.aws(HEARTBEAT)[0].second == 0
    assert_drained(world, completed_at=70)


def test_start_replaces_the_stop(world: World) -> None:
    """A start that takes the stop's place before systemd acts on it leaves runnerd active: it is stopped again."""
    world.set(lifecycle="0 Terminated", drain_seconds=50, lost_stops=1)
    assert world.run() == 0
    assert [call.second for call in world.stops] == [0, 10]
    assert_drained(world, completed_at=60)


def test_no_stop_without_the_marker(world: World) -> None:
    """While the marker can't be created, runnerd isn't stopped, and heartbeats hold the host. The error is logged."""
    world.marker.parent.rmdir()
    world.set(lifecycle="0 Terminated", end=1000)
    assert world.run() == -signal.SIGKILL
    assert not world.stops
    assert [call.second for call in world.aws()] == [0, 300, 600, 900]
    assert "can't create" in world.output

    world.marker.parent.mkdir()
    world.set(end=7200)
    assert world.run() == 0
    assert world.stops[0].args[-1] == "marker"


def test_killed_in_the_drain(world: World) -> None:
    """Killed and started again, with no instance metadata now: no second stop, a heartbeat at once, one completion."""
    world.set(lifecycle="0 Terminated\n10 ERROR", drain_seconds=1000, end=400)
    assert world.run() == -signal.SIGKILL
    world.set(end=7200)
    assert world.run() == 0
    assert len(world.stops) == 1
    assert [call.second for call in world.aws(HEARTBEAT)] == [0, 300, 400, 700]
    assert len(world.aws(COMPLETE)) == 1
    assert_drained(world, completed_at=1000)


@pytest.mark.parametrize("name", ["HUP", "INT", "TERM"])
@pytest.mark.parametrize("state, second", [("waiting", 30), ("draining", 200), ("completing", 520)])
def test_ended_by_a_signal(world: World, name: str, state: str, second: int) -> None:
    """
    Ended by a signal before the completion, the script fails, and started again it carries on.

    It must not end by the signal itself: systemd takes that for a clean end, and doesn't start the unit again.
    """
    world.set(lifecycle="0 InService\n100 Terminated", drain_seconds=400, signal=f"{second} {name}")
    world.fail(COMPLETE, times=3)
    code = world.run()
    # bash 3.2, macOS's, doesn't run the trap for an INT that comes during a command: it carries on to the completion.
    if code or name != "INT":
        assert code == 1
        assert world.marker.exists() == (state != "waiting")
        assert not world.aws(COMPLETE) or state == "completing"
        assert world.run() == 0
    assert len(world.stops) == 1
    assert_drained(world, completed_at=530)


def test_names_from_the_environment(world: World) -> None:
    """Every AWS call names the region, the group, the hook and the instance, as the environment gives them."""
    world.set(lifecycle="0 Terminated", drain_seconds=700)
    world.fail(HEARTBEAT, times=1)
    world.fail(COMPLETE, times=1)
    assert world.run() == 0
    assert {call.args[1] for call in world.aws()} == {HEARTBEAT, COMPLETE}
    for call in world.aws():
        names: Dict[str, Optional[str]] = {
            "AWS_REGION": call.option("--region"),
            "ASG_NAME": call.option("--auto-scaling-group-name"),
            "LIFECYCLE_HOOK_NAME": call.option("--lifecycle-hook-name"),
            "INSTANCE_ID": call.option("--instance-id"),
        }
        assert names == World.ENVIRONMENT


@pytest.mark.parametrize("name", World.ENVIRONMENT)
def test_name_missing(world: World, name: str, monkeypatch: pytest.MonkeyPatch) -> None:
    """Without one of its names the script does nothing, says which, and exits non-zero: systemd starts it again."""
    monkeypatch.setattr(World, "ENVIRONMENT", {**World.ENVIRONMENT, name: ""})
    assert world.run() > 0
    assert name in world.output
    assert not world.calls
