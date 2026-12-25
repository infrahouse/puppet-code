"""
Tests of ``profile::runnerd_host`` on hosts: containers of Ubuntu 24.04 with systemd, on which Puppet applies the
profile as it ships.

systemd, apt and Puppet are real. ``snap``, ``multipass``, ``git``, ``nft``, runnerd and ``ih-github`` are the stand-ins
of ``bin/`` and ``runnerd/``. They write down what is done to the host, and a test can make any call of theirs fail.

Needs Docker, whose containers may be privileged: systemd runs in them. The hosts converge at the same time, before the
first test looks at one: most of what a host does is wait.
"""

import json
import subprocess
import time
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path
from typing import Callable, Dict, List, NamedTuple, Optional

import pytest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PROFILE = ROOT / "modules/profile"
TREES = [ROOT / "environments/development/modules/profile", ROOT / "environments/sandbox/modules/profile"]
IMAGE = "runnerd-host-test"

COMMIT = "57a05bfbfdfde142319d59779e9e8a861e66c764"
OTHER_COMMIT = "0123456789abcdef0123456789abcdef01234567"
SLOT_IMAGE = "/var/snap/multipass/common/slot-cache/slot.qcow2"
MULTIPASSD = "snap.multipass.multipassd.service"
UNITS = ["runnerd.service", "runnerd-slot-rules.service", MULTIPASSD]

# The `runnerd` fact of a module that doesn't pass the slot image's keys yet, and those keys.
OLDER_FACT = {
    "github_org_name": "example",
    "github_app_id": 123456,
    "github_app_kms_key_arn": "arn:aws:kms:us-west-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab",
    "labels": ["self-hosted", "Linux", "X64"],
    "slots": 3,
    "slot_vcpus": 2,
    "slot_memory_gb": 4,
    "termination_hook_name": "drain",
    "asg_name": "actions-runner-runnerd-AbC123",
    "aws_region": "us-west-1",
}
SLOT_IMAGE_KEYS = {
    "slot_disk_gb": 30,
    "slot_image_bucket": "example-pool-runnerd",
    "packages": ["zsh", "golang"],
    "apt_repositories": [],
    "prepull_images": ["postgres:18"],
}
FACT = {**OLDER_FACT, **SLOT_IMAGE_KEYS}

# What a new host does, in its order. The packages are apt's, and the clone can't come before git is one of them.
SNAPD = "snap wait system seed.loaded"
INSTALL = "snap install multipass"
HOLD = "snap refresh --hold multipass"
CLONE = "git clone --quiet https://github.com/infrahouse/runnerd.git /root/runnerd"
CHECKOUT = f"git -C /root/runnerd checkout --quiet --detach {COMMIT}"
RULES = ["nft -f /etc/runnerd/slots.nft", "nft -f /etc/runnerd/slots-bridge-name.nft"]
NAMES = "runnerd-check-names"
GET_IMAGE = (
    "ih-github runner-slot-image --bucket example-pool-runnerd --region us-west-1 "
    f"--config /etc/runnerd/image.json --output {SLOT_IMAGE} --timeout 900"
)
BUILD = "runnerd.py build --force --config /etc/runnerd/runnerd.json"
RUN = "runnerd.py run --config /etc/runnerd/runnerd.json"
NEW_HOST = [SNAPD, INSTALL, HOLD, CLONE, CHECKOUT, *RULES, NAMES, GET_IMAGE, BUILD, RUN]


class Run(NamedTuple):
    """
    One Puppet run.

    :param code: Puppet's detailed exit code: 0 nothing changed, 2 changes, 4 and 6 failures, 1 no catalog.
    :param output: What Puppet printed.
    :param actions: What was done to the host in this run, by the stand-ins.
    :param runnerd: runnerd's unit after the run: ``ActiveState``, and ``UnitFileState`` if the unit is there.
    """

    code: int
    output: str
    actions: List[str]
    runnerd: List[str]


class Host:
    """
    A container that Puppet can converge.

    :param name: What the host is for: a part of the container's name.
    :param fact: The host's ``runnerd`` fact.
    """

    def __init__(self, name: str, fact: Dict[str, object]) -> None:
        self.container = f"{IMAGE}-{name}"
        self._docker("rm", "--force", self.container)
        self._docker(
            "run", "--detach", "--privileged", "--cgroupns=private", "--network=none", "--tmpfs=/run", "--tmpfs=/tmp",
            f"--name={self.container}", f"--volume={PROFILE}:/profile:ro", IMAGE, check=True,
        )  # fmt: skip
        self.sh("mkdir -p /world/modules && cp -r /profile /world/modules/profile")
        self.sh("until systemctl is-system-running 2>&1 | grep -qE 'running|degraded'; do sleep 0.2; done")
        self.write("/etc/facter/facts.d/ec2.json", json.dumps({"ec2_metadata": {"instance-id": "i-0123456789abcdef0"}}))
        self.set_fact(fact)

    @staticmethod
    def _docker(*args: str, check: bool = False, text: Optional[str] = None) -> "subprocess.CompletedProcess[str]":
        return subprocess.run(["docker", *args], capture_output=True, text=True, check=check, input=text)

    def remove(self) -> None:
        """Removes the container."""
        self._docker("rm", "--force", self.container)

    def ask(self, script: str) -> "subprocess.CompletedProcess[str]":
        """
        :param script: A bash script to run on the host.
        :return: Its exit code and its output.
        """
        return self._docker("exec", self.container, "bash", "-c", script)

    def sh(self, script: str) -> str:
        """
        :param script: A bash script to run on the host, which must succeed.
        :return: Its standard output.
        """
        done = self.ask(script)
        assert done.returncode == 0, f"{script}: {done.stdout}{done.stderr}"
        return done.stdout

    def write(self, path: str, text: str) -> None:
        """
        :param path: A file on the host, whose directory is made if need be.
        :param text: Its new content.
        """
        self._docker(
            "exec", "--interactive", self.container, "bash", "-c", f"mkdir -p $(dirname {path}) && cat > {path}",
            check=True, text=text,
        )  # fmt: skip

    def set_fact(self, fact: Dict[str, object]) -> None:
        """
        :param fact: The host's ``runnerd`` fact from now on.
        """
        self.write("/etc/facter/facts.d/custom.json", json.dumps({"runnerd": fact}))

    def actions(self) -> List[str]:
        """
        :return: What was done to the host so far.
        """
        return self.sh("cat /world/actions").splitlines()

    def json(self, path: str) -> Dict[str, object]:
        """
        :param path: A JSON file on the host.
        :return: Its content.
        """
        return json.loads(self.sh(f"cat {path}"))

    def starts(self) -> str:
        """
        :return: When each of the three services that must never restart became active, and as which process.
        """
        names = " ".join(UNITS)
        return self.sh(f"systemctl show --property=Id,ActiveEnterTimestampMonotonic,MainPID,InvocationID {names}")

    def puppet(self) -> Run:
        """
        Runs Puppet once.

        :return: The run.
        """
        before = len(self.actions())
        done = self.ask(
            "puppet apply --detailed-exitcodes --color=false --modulepath "
            "/world/modules:/usr/share/puppet/modules:/usr/share/puppet/vendor_modules /world/site.pp 2>&1"
        )
        # runnerd's first line comes from its process, a moment after systemd has started it.
        time.sleep(1)
        unit = "systemctl show --property=ActiveState,UnitFileState --value runnerd.service"
        return Run(done.returncode, done.stdout, self.actions()[before:], self.sh(unit).split())

    def runnerd_is_up(self) -> bool:
        """
        :return: Whether runnerd is enabled and running.
        """
        return self.ask("systemctl is-active runnerd.service && systemctl is-enabled runnerd.service").returncode == 0


class Converged(NamedTuple):
    """
    A host, with the Puppet runs it had and what else its scenario wrote down.

    :param host: The host.
    :param runs: Its Puppet runs, in order.
    :param notes: What the scenario saw between them.
    """

    host: Host
    runs: List[Run]
    notes: Dict[str, object]


def new_host() -> Converged:
    """A new host: Puppet runs twice, then a third time with another commit of runnerd for the pin."""
    host = Host("new", FACT)
    runs = [host.puppet()]
    notes: Dict[str, object] = {"starts": host.starts()}
    runs.append(host.puppet())
    host.sh(f"sed -i s/{COMMIT}/{OTHER_COMMIT}/ /world/modules/profile/manifests/runnerd_host.pp")
    runs.append(host.puppet())
    notes["starts at the end"] = host.starts()
    return Converged(host, runs, notes)


# Steps to break, in the order they come in: the resource that fails, what breaks it, what mends it, and what Puppet's
# log has to say. `made to fail` is a stand-in's, printed by the call that failed.
FAILURES = {
    "snapd isn't ready": ("Exec[runnerd-host-snapd]", "^snap wait", f"stand-in: {SNAPD}: made to fail"),
    "no Multipass": ("Exec[runnerd-host-multipass]", "^snap install", f"stand-in: {INSTALL}: made to fail"),
    "no hold": ("Exec[runnerd-host-multipass-hold]", "^snap refresh", f"stand-in: {HOLD}: made to fail"),
    "multipassd doesn't answer": (
        "Exec[runnerd-host-multipassd]",
        "^multipass list$",
        "stand-in: multipass list: made to fail",
    ),
    "a package that isn't there": ("Package[nftables]", ("mv", "/world/packages/nftables.deb"), "nftables"),
    "no clone": ("Exec[runnerd-host-clone]", "^git clone", f"stand-in: {CLONE}: made to fail"),
    "no such commit": ("Exec[runnerd-host-checkout]", "^git .* checkout", f"stand-in: {CHECKOUT}: made to fail"),
    "another commit": (
        "Exec[runnerd-host-checkout]",
        ("touch", "/world/checkout-does-nothing"),
        f"/root/runnerd is not at {COMMIT} after its checkout",
    ),
    "a clone without a rules' file": (
        "File[/etc/runnerd/slots.nft]",
        ("mv", "/root/runnerd/linux/slots.nft"),
        "/root/runnerd/linux/slots.nft",
    ),
    "the rules don't load": ("Service[runnerd-slot-rules.service]", "^nft ", "runnerd-slot-rules.service"),
    "other names": ("Exec[runnerd-host-names]", "^runnerd-check-names", f"stand-in: {NAMES}: made to fail"),
    "no image": ("Exec[runnerd-host-image]", "^ih-github", f"stand-in: {GET_IMAGE}: made to fail"),
    "a slot that isn't built": (
        "Exec[runnerd-host-slots]",
        r"^runnerd\.py build",
        f"stand-in: {BUILD}: made to fail at runnerd-2",
    ),
}


def failing_host() -> Converged:
    """
    A host on which every step fails once, one after the other. Each time, Puppet runs until the step that is broken;
    then it is mended, and the next one breaks. At the end Puppet runs with nothing broken.
    """
    host = Host("failing", FACT)
    # Otherwise the step would wait five minutes for an answer.
    steps = "/world/modules/profile/manifests/runnerd_host/slots.pp"
    host.sh(f"sed -i 's/multipassd_answers}} 300/multipassd_answers}} 25/' {steps}")
    runs = []
    for _, how, _ in FAILURES.values():
        if isinstance(how, str):
            host.write("/world/fail", how)
            runs.append(host.puppet())
            host.write("/world/fail", "")
        elif how[0] == "touch":
            host.sh(f"touch {how[1]}")
            runs.append(host.puppet())
            host.sh(f"rm {how[1]}")
        else:
            host.sh(f"mv {how[1]} /world/away")
            runs.append(host.puppet())
            host.sh(f"mv /world/away {how[1]}")
    notes: Dict[str, object] = {"vms": host.sh("ls -R /world/vms")}
    runs.append(host.puppet())
    return Converged(host, runs, notes)


def make_a_host_with_slots(host: Host) -> None:
    """
    Makes a host as an image that ships its slots boots: Multipass, runnerd at an older commit, the slots' rules and
    both units, runnerd's disabled, and three slots with their snapshots. qemu-utils isn't there.

    :param host: A new host.
    """
    host.sh(
        f"""
        set -e
        snap wait system seed.loaded; snap install multipass > /dev/null; snap refresh --hold multipass > /dev/null
        apt-get install -y -q nftables git > /dev/null 2>&1
        git clone --quiet https://github.com/infrahouse/runnerd.git /root/runnerd
        rm /root/runnerd/slot.yaml
        echo {OTHER_COMMIT} > /root/runnerd/.git/HEAD
        mkdir -p /etc/runnerd
        cp /root/runnerd/linux/*.nft /etc/runnerd/
        cp /root/runnerd/linux/runnerd-slot-rules /usr/local/sbin/
        cp /root/runnerd/linux/*.service /etc/systemd/system/
        systemctl daemon-reload
        systemctl enable --now runnerd-slot-rules.service
        for n in 1 2 3; do mkdir /world/vms/runnerd-$n; touch /world/vms/runnerd-$n/clean; done
        sleep 10
        """
    )


def shipped_host() -> Converged:
    """A host whose image shipped the slots, with the older fact: two runs. Then the newer fact, and another run."""
    host = Host("shipped", OLDER_FACT)
    make_a_host_with_slots(host)
    notes: Dict[str, object] = {"files": host.sh("find /root/runnerd /world/vms /usr/local/sbin -type f | sort")}
    runs = [host.puppet()]
    notes["config"] = host.json("/etc/runnerd/runnerd.json")
    notes["starts"] = host.starts()
    runs.append(host.puppet())
    host.set_fact(FACT)
    runs.append(host.puppet())
    notes["starts at the end"] = host.starts()
    return Converged(host, runs, notes)


def older_fact_host() -> Converged:
    """A host that has to make its slots, with the older fact; then with every key but the bucket."""
    host = Host("older-fact", OLDER_FACT)
    runs = [host.puppet()]
    host.set_fact({key: value for key, value in FACT.items() if key != "slot_image_bucket"})
    runs.append(host.puppet())
    return Converged(host, runs, {})


def silent_host() -> Converged:
    """A host with the slots of its image, on which Multipass doesn't answer, and then does."""
    host = Host("silent", FACT)
    make_a_host_with_slots(host)
    # Otherwise Puppet would wait two minutes for an answer.
    host.sh("sed -i 's/ANSWER_SECONDS=120/ANSWER_SECONDS=2/' /world/modules/profile/files/runnerd_host/slots-state.sh")
    host.write("/world/fail", "^multipass list")
    runs = [host.puppet()]
    host.write("/world/fail", "")
    runs.append(host.puppet())
    return Converged(host, runs, {})


SCENARIOS: List[Callable[[], Converged]] = [new_host, failing_host, shipped_host, older_fact_host, silent_host]


@pytest.fixture(name="hosts", scope="session")
def _hosts():
    """
    :return: Of each scenario, by its function, the host as it is at the scenario's end.
    """
    subprocess.run(["docker", "build", "--quiet", f"--tag={IMAGE}", str(HERE)], check=True, capture_output=True)
    with ThreadPoolExecutor(len(SCENARIOS)) as pool:
        futures: Dict[Callable[[], Converged], "Future[Converged]"] = {
            scenario: pool.submit(scenario) for scenario in SCENARIOS
        }
    yield futures
    for future in futures.values():
        if future.exception() is None:
            future.result().host.remove()


class TestNewHost:
    """A host that boots an ordinary Ubuntu image."""

    @pytest.fixture(name="new")
    def _new(self, hosts) -> Converged:
        return hosts[new_host].result()

    def test_it_ends_with_runnerd_serving(self, new):
        """The first run succeeds, and leaves runnerd enabled and running."""
        assert new.runs[0].code == 2, new.runs[0].output
        assert new.host.runnerd_is_up()

    def test_the_steps_come_in_the_readmes_order(self, new):
        """Each step runs once, and runnerd starts last."""
        assert new.runs[0].actions == NEW_HOST

    def test_a_second_run_does_nothing(self, new):
        """Nothing is done to the host, and Puppet reports no change."""
        assert (new.runs[1].code, new.runs[1].actions) == (0, []), new.runs[1].output

    def test_a_new_pin_changes_nothing(self, new):
        """The host keeps the runnerd it has."""
        assert (new.runs[2].code, new.runs[2].actions) == (0, []), new.runs[2].output
        assert new.host.sh("cat /root/runnerd/.git/HEAD").strip() == COMMIT

    def test_no_run_restarts_a_service(self, new):
        """The three services are the processes that the first run left."""
        assert new.notes["starts at the end"] == new.notes["starts"]

    def test_multipassd_had_restarted_by_itself_before_the_first_vm(self, new):
        """The stand-in restarts once after its install, as the real one does, and the host waited that out."""
        assert new.host.sh("cat /world/daemon").count("started") == 2

    def test_the_slots(self, new):
        """Three, each with its snapshot."""
        assert new.host.sh("cd /world/vms && ls -d */clean").split() == [f"runnerd-{n}/clean" for n in (1, 2, 3)]

    def test_the_configs(self, new):
        """The image is made from base.yaml with the pool's contents, and the slots from the image."""
        image, runnerd = new.host.json("/etc/runnerd/image.json"), new.host.json("/etc/runnerd/runnerd.json")
        assert (image["cloud_init"], image["slots"], image["disk"]) == ("/root/runnerd/base.yaml", 1, "30G")
        assert "image" not in image
        contents = ("packages", "apt_repositories", "prepull_images")
        assert {key: image[key] for key in contents} == {key: FACT[key] for key in contents}
        assert runnerd["image"] == f"file://{SLOT_IMAGE}"
        assert (runnerd["cloud_init"], runnerd["slots"], runnerd["disk"]) == ("/root/runnerd/slot.yaml", 3, "30G")
        assert not set(contents) & set(runnerd)

    def test_the_rules_unit_holds_multipassd(self, new):
        """Enabled, the rules' unit is one that multipassd requires: no slot runs without the rules."""
        assert "runnerd-slot-rules.service" in new.host.sh(f"systemctl show --property=Requires {MULTIPASSD}")


    def test_a_step_that_takes_too_long_says_so(self, new):
        """With what the command printed until then, in ASCII, and with timeout(1)'s exit code."""
        script = "/world/modules/profile/files/runnerd_host/run-step.sh"
        done = new.host.ask(f"bash {script} 1 bash -c 'echo half a caf\u00e9; sleep 60'")
        assert (done.returncode, done.stdout.splitlines()) == (
            124,
            ["half a caf??", "run-step.sh: ended after 1 s: bash -c echo half a caf\u00e9; sleep 60"],
        )
        assert new.host.ask(f"bash {script} 9 bash -c 'echo no; exit 3'").returncode == 3

    def test_a_steps_output_is_what_a_terminal_ends_up_showing(self, new):
        """Without Multipass's spinner and percentages, which would bury the reason of a failure in one long line.

        The bytes are Multipass 1.17's, as it prints them into a pipe.
        """
        script = "/world/modules/profile/files/runnerd_host/run-step.sh"
        erase = r"\033[2K\033[0A\033[0E"
        spinner = r" \b/\b-\b\\\b|\b "
        printed = rf"{erase}Creating a-1 in zone1 {spinner}{erase}\rRetrieving image: 0%%\rRetrieving image: 99%%"
        new.host.write("/tmp/multipass", f"printf '{printed}{erase}launch failed: no\\nat all\\r\\n'; locale charmap\n")
        done = new.host.ask(f"bash {script} 9 bash /tmp/multipass")
        assert done.stdout.splitlines() == ["launch failed: no", "at all", "UTF-8"]


class TestFailures:
    """A host on which every step fails once."""

    @pytest.fixture(name="failing")
    def _failing(self, hosts) -> Converged:
        return hosts[failing_host].result()

    @pytest.mark.parametrize("failure", FAILURES)
    def test_a_step_that_fails_stops_the_run(self, failing, failure):
        """Puppet's log says which step and why, and runnerd isn't started, nor enabled."""
        resource, _, said = FAILURES[failure]
        run = failing.runs[list(FAILURES).index(failure)]
        assert run.code in (4, 6), run.output
        assert said in run.output
        kind, title = resource[:-1].split("[")
        errors = [line for line in run.output.splitlines() if line.startswith("Error: ")]
        assert any(f"{kind}[{title}]" in line for line in errors), errors
        assert run.runnerd in (["inactive"], ["inactive", "disabled"])
        assert RUN not in run.actions

    def test_what_is_done_isnt_done_again(self, failing):
        """
        Over all the runs: each step ran until it had worked, and never after. The names' check, the image and the
        build are each asked for twice, once in vain.
        """
        actions = failing.host.actions()
        expected = [
            *[SNAPD] * 2, *[INSTALL] * 2, *[HOLD] * 2, *[CLONE] * 2, *[CHECKOUT] * 3, RULES[0],
            *RULES, *[NAMES] * 2, *[GET_IMAGE] * 2, *[BUILD] * 2, RUN,
        ]  # fmt: skip
        assert actions == expected

    def test_a_slot_without_its_snapshot_is_made_again(self, failing):
        """The failed build left one, which a build without --force would take for built."""
        assert "runnerd-2" in failing.notes["vms"]
        assert failing.host.sh("cd /world/vms && ls -d */clean").split() == [f"runnerd-{n}/clean" for n in (1, 2, 3)]

    def test_the_last_run_ends_with_runnerd_serving(self, failing):
        """Once nothing is broken any more."""
        assert failing.runs[-1].code == 2, failing.runs[-1].output
        assert failing.host.runnerd_is_up()


class TestShippedSlots:
    """A host whose image has it all, with an older runnerd and without qemu-utils."""

    @pytest.fixture(name="shipped")
    def _shipped(self, hosts) -> Converged:
        return hosts[shipped_host].result()

    def test_runnerd_starts_and_nothing_else_is_done(self, shipped):
        """With the older fact, which has none of the slot image's keys."""
        assert shipped.runs[0].code == 2, shipped.runs[0].output
        assert shipped.runs[0].actions == [RUN]
        assert shipped.host.runnerd_is_up()

    def test_the_config_is_todays(self, shipped):
        """It names no slot image and no disk."""
        assert shipped.notes["config"] == {
            "org": "example",
            "host": "runnerd",
            "runner_prefix": "i-0123456789abcdef0",
            "multipass": "/snap/bin/multipass",
            "slots": 3,
            "cpus": 2,
            "memory": "4G",
            "cloud_init": "/root/runnerd/base.yaml",
            "labels": ["self-hosted", "Linux", "X64"],
            "token_command": [
                "/usr/local/bin/ih-github", "runner-app-token", "--app-id", "123456",
                "--kms-key-arn", OLDER_FACT["github_app_kms_key_arn"], "--org", "example",
            ],
            "reset": "snapshot",
        }  # fmt: skip

    def test_later_runs_change_nothing(self, shipped):
        """The second one with the same fact, the third one with every key."""
        for run in shipped.runs[1:]:
            assert (run.code, run.actions) == (0, []), run.output
        assert shipped.notes["starts at the end"] == shipped.notes["starts"]

    def test_what_the_image_has_stays(self, shipped):
        """No package, no config of an image, no slot image, and no file of the clone's, more or less."""
        assert shipped.host.ask("dpkg-query --status qemu-utils").returncode != 0
        made = "/etc/runnerd/image.json /var/lib/runnerd-host /var/snap/multipass/common/*"
        assert shipped.host.ask(f"ls -d {made}").stdout == ""
        after = shipped.host.sh("find /root/runnerd /world/vms /usr/local/sbin -type f | sort")
        assert set(after.split()) - set(shipped.notes["files"].split()) == {"/usr/local/sbin/runnerd-drain"}
        assert shipped.host.sh("cat /root/runnerd/.git/HEAD").strip() == OTHER_COMMIT


class TestOtherHosts:
    """Hosts that Puppet refuses."""

    def test_a_host_that_makes_its_slots_needs_the_bucket(self, hosts):
        """It says so, and does nothing."""
        older, no_bucket = hosts[older_fact_host].result().runs
        assert "has no slot_disk_gb, no slot_image_bucket, no packages, " in older.output
        said = "This host makes its own slots, and its fact 'runnerd' has no slot_image_bucket (file:"
        assert said in no_bucket.output
        for run in (older, no_bucket):
            assert (run.code, run.actions, run.runnerd) == (1, [], ["inactive"])

    def test_a_multipass_that_doesnt_answer_isnt_a_new_host(self, hosts):
        """Puppet says that it can't tell, and starts nothing. With an answer, it sees the slots."""
        silent, answering = hosts[silent_host].result().runs
        assert silent.code == 1
        assert "can't tell whether this host has its slots: multipass list --snapshots fails" in silent.output
        assert "multipass list --snapshots --format csv: made to fail" in silent.output
        assert (silent.actions, silent.runnerd) == ([], ["inactive", "disabled"])
        assert (answering.code, answering.actions) == (2, [RUN]), answering.output


def test_the_three_trees_are_the_same():
    """The hosts here have the production tree's profile. The other two have the same files."""
    ours = sorted(
        path.relative_to(PROFILE)
        for path in [PROFILE / "manifests/runnerd_host.pp", *PROFILE.glob("*/runnerd_host/*")]
        if path.is_file()
    )
    assert len(ours) > 5
    for tree in TREES:
        theirs = sorted(
            path.relative_to(tree)
            for path in [tree / "manifests/runnerd_host.pp", *tree.glob("*/runnerd_host/*")]
            if path.is_file()
        )
        assert theirs == ours
        assert [path for path in ours if (tree / path).read_bytes() != (PROFILE / path).read_bytes()] == []
