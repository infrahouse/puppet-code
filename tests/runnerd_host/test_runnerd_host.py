"""
Tests of ``profile::runnerd_host`` on hosts: containers of Ubuntu 24.04 with systemd, on which Puppet applies the
profile as it ships.

systemd, apt and Puppet are real. ``snap``, ``multipass``, ``git``, ``nft``, runnerd and ``ih-github`` are the stand-ins
of ``bin/`` and ``runnerd/``. They write down what is done to the host, and a test can make any call of theirs fail.

Needs Docker, whose containers may be privileged: systemd runs in them. The hosts converge at the same time, before the
first test looks at one: most of what a host does is wait. Two runs of these tests don't meet: each has containers of
its own, and removes them at its end, also when a scenario fails.
"""

import json
import subprocess
import time
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path
from typing import Dict, Iterator, List, NamedTuple, Optional

import pytest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PROFILE = ROOT / "modules/profile"
TREES = [ROOT / "environments/development/modules/profile", ROOT / "environments/sandbox/modules/profile"]

COMMIT = "57a05bfbfdfde142319d59779e9e8a861e66c764"
OLDER_COMMIT = "0123456789abcdef0123456789abcdef01234567"
LATER_COMMIT = "f" * 40
SLOT_IMAGE = "/var/snap/multipass/common/slot-cache/slot.qcow2"
SLOTS = ["runnerd-1", "runnerd-2", "runnerd-3"]
MULTIPASSD = "snap.multipass.multipassd.service"
UNITS = ["runnerd.service", "runnerd-slot-rules.service", MULTIPASSD]
# The host's file that says that its Auto Scaling group is ending it: see profile::runnerd_host::drain.
TERMINATING = "/var/lib/runnerd-drain/terminating"
# A slot goes, and comes back. runnerd begins to stop, and takes until the test lets it end.
TAKE_A_SLOT = "mv /world/vms/runnerd-3 /world/away"
BRING_IT_BACK = "[ ! -e /world/away ] || mv /world/away /world/vms/runnerd-3"
BEGIN_A_STOP = "touch /world/draining; systemctl stop --no-block runnerd.service; sleep 1"
LACKS_A_SLOT = "runnerd isn't started: this host lacks runnerd-3, or its snapshot 'clean'"
# The step that looks for the slots and starts runnerd.
START = "Exec[runnerd-host-start]"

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

    @property
    def errors(self) -> List[str]:
        """
        :return: The lines of Puppet's log that are errors.
        """
        return [line for line in self.output.splitlines() if line.startswith("Error: ")]


class Docker:
    """The Docker client, with the image of the hosts and every container that these tests have made."""

    # What takes longest is a Puppet run that waits for multipassd, and the image's first build.
    SECONDS = 600

    def __init__(self) -> None:
        self._containers: List[str] = []
        self._image = ""

    def build(self, directory: Path) -> None:
        """
        Builds the image. The hosts run it by its ID: another run's build may take the tag over meanwhile.

        :param directory: Where its Dockerfile is.
        """
        self._image = self.run("build", "--quiet", "--tag=runnerd-host-test", str(directory), check=True).stdout.strip()

    def remove_containers(self) -> None:
        """Removes every container that was made here, whatever became of it."""
        if self._containers:
            self.run("rm", "--force", "--volumes", *self._containers, check=True)

    def run(self, *args: str, check: bool = False, text: Optional[str] = None) -> "subprocess.CompletedProcess[str]":
        """
        :param args: The arguments of ``docker``.
        :param check: Whether a failure raises.
        :param text: Its standard input.
        :return: Its exit code and its output.
        :raises subprocess.CalledProcessError: with ``check``, when it fails.
        :raises subprocess.TimeoutExpired: when it takes too long.
        """
        return subprocess.run(
            ["docker", *args], capture_output=True, text=True, check=check, input=text, timeout=self.SECONDS
        )

    def start(self, *options: str) -> str:
        """
        Makes a container and starts it. From when it is made, it is one that remove_containers() removes.

        :param options: Options of ``docker create``.
        :return: The container's ID.
        """
        container = self.run("create", *options, self._image, check=True).stdout.strip()
        self._containers.append(container)
        self.run("start", container, check=True)
        return container


class Host:
    """
    A container that Puppet can converge.

    :param docker: The Docker client.
    :param fact: The host's ``runnerd`` fact.
    """

    BOOT_SECONDS = 60

    def __init__(self, docker: Docker, fact: Dict[str, object]) -> None:
        self._docker = docker
        self._container = docker.start(
            "--privileged",
            "--cgroupns=private",
            "--network=none",
            "--tmpfs=/run",
            "--tmpfs=/tmp",
            f"--volume={PROFILE}:/profile:ro",
        )
        self._wait_until_booted()
        self.sh("mkdir -p /world/modules && cp -r /profile /world/modules/profile")
        self.write("/etc/facter/facts.d/ec2.json", json.dumps({"ec2_metadata": {"instance-id": "i-0123456789abcdef0"}}))
        self.write("/world/commits", f"{OLDER_COMMIT}\n{COMMIT}\n{LATER_COMMIT}\n")
        self.set_fact(fact)

    @property
    def actions(self) -> List[str]:
        """
        :return: What was done to the host so far.
        """
        return self.sh("cat /world/actions").splitlines()

    @property
    def runnerd_is_up(self) -> bool:
        """
        :return: Whether runnerd is enabled and running.
        """
        return self.ask("systemctl is-active runnerd.service && systemctl is-enabled runnerd.service").returncode == 0

    @property
    def slots(self) -> List[str]:
        """
        :return: The VMs that have their snapshot.
        """
        return self.sh("cd /world/vms && ls -d */clean").replace("/clean", "").split()

    @property
    def starts(self) -> str:
        """
        :return: When each of the three services that must never restart became active, and as which process.
        """
        names = " ".join(UNITS)
        return self.sh(f"systemctl show --property=Id,ActiveEnterTimestampMonotonic,MainPID,InvocationID {names}")

    def ask(self, script: str) -> "subprocess.CompletedProcess[str]":
        """
        :param script: A bash script to run on the host.
        :return: Its exit code and its output.
        """
        return self._docker.run("exec", self._container, "bash", "-c", script)

    def end_the_stop(self) -> List[str]:
        """
        Lets a stop that BEGIN_A_STOP began come to its end.

        :return: systemd's jobs for runnerd while the stop lasted, then runnerd's state after it. Had a start been
            queued, it would be among the jobs, and runnerd would be up again.
        """
        jobs = self.sh("systemctl list-jobs --no-legend runnerd.service | awk '{print $3}'").split()
        ended = "rm /world/draining; sleep 2; systemctl show --property=ActiveState --value runnerd.service"
        return [*jobs, self.sh(ended).strip()]

    def fail(self, calls: str) -> None:
        """
        :param calls: What the stand-ins fail from now on: an extended regular expression, or nothing for no call.
        """
        self.write("/world/fail", calls)

    def json(self, path: str) -> Dict[str, object]:
        """
        :param path: A JSON file on the host.
        :return: Its content.
        """
        return json.loads(self.sh(f"cat {path}"))

    def puppet(self) -> Run:
        """
        Runs Puppet once.

        :return: The run.
        """
        before = len(self.actions)
        done = self.ask(
            "puppet apply --detailed-exitcodes --color=false --modulepath "
            "/world/modules:/usr/share/puppet/modules:/usr/share/puppet/vendor_modules /world/site.pp 2>&1"
        )
        # runnerd's first line comes from its process, a moment after systemd has started it.
        time.sleep(1)
        unit = "systemctl show --property=ActiveState,UnitFileState --value runnerd.service"
        return Run(done.returncode, done.stdout, self.actions[before:], self.sh(unit).split())

    def set_fact(self, fact: Dict[str, object]) -> None:
        """
        :param fact: The host's ``runnerd`` fact from now on.
        """
        self.write("/etc/facter/facts.d/custom.json", json.dumps({"runnerd": fact}))

    def sh(self, script: str) -> str:
        """
        :param script: A bash script to run on the host, which must succeed.
        :return: Its standard output.
        """
        done = self.ask(script)
        assert done.returncode == 0, f"{script}: {done.stdout}{done.stderr}"
        return done.stdout

    def ship_slots(self) -> None:
        """
        Makes a new host one that has booted an image with its slots: Multipass, runnerd at an older commit, the slots'
        rules and both units, runnerd's disabled, and three slots with their snapshots. qemu-utils isn't there.
        """
        self.sh(f"""
            set -e
            snap wait system seed.loaded; snap install multipass > /dev/null; snap refresh --hold multipass > /dev/null
            apt-get install -y -q nftables git > /dev/null 2>&1
            git clone --quiet https://github.com/infrahouse/runnerd.git /root/runnerd
            rm /root/runnerd/slot.yaml
            echo {OLDER_COMMIT} | tee /root/runnerd/.git/commits > /root/runnerd/.git/HEAD
            mkdir -p /etc/runnerd
            cp /root/runnerd/linux/*.nft /etc/runnerd/
            cp /root/runnerd/linux/runnerd-slot-rules /usr/local/sbin/
            cp /root/runnerd/linux/*.service /etc/systemd/system/
            systemctl daemon-reload
            systemctl enable --now runnerd-slot-rules.service
            for n in 1 2 3; do mkdir /world/vms/runnerd-$n; touch /world/vms/runnerd-$n/clean; done
            sleep 10
            """)

    def shorten_the_wait_for_an_answer(self) -> None:
        """Puppet gives Multipass two minutes to list the slots. Here two seconds, for a host where it never does."""
        script = "/world/modules/profile/files/runnerd_host/slots.sh"
        self.sh(f"grep -q ANSWER_SECONDS=120 {script} && sed -i s/ANSWER_SECONDS=120/ANSWER_SECONDS=2/ {script}")

    def write(self, path: str, text: str) -> None:
        """
        :param path: A file on the host, whose directory is made if need be.
        :param text: Its new content.
        """
        script = f"mkdir -p $(dirname {path}) && cat > {path}"
        self._docker.run("exec", "--interactive", self._container, "bash", "-c", script, check=True, text=text)

    def _wait_until_booted(self) -> None:
        """
        :raises TimeoutError: when systemd hasn't started everything in time.
        """
        deadline = time.monotonic() + self.BOOT_SECONDS
        while (state := self.ask("systemctl is-system-running 2>&1").stdout.strip()) not in ("running", "degraded"):
            if time.monotonic() > deadline:
                raise TimeoutError(f"the host has not booted in {self.BOOT_SECONDS} s, systemd says: {state}")
            time.sleep(0.2)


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


# Of each scenario, by its name, the host as it is at the scenario's end.
Hosts = Dict[str, Future[Converged]]


# Steps to break, in the order they come in: the resource that fails, what breaks it, what mends it, and what Puppet's
# log has to say. `made to fail` is a stand-in's, printed by the call that failed.
FAILURES = {
    "snapd isn't ready": ("Exec[runnerd-host-snapd]", "^snap wait", f"stand-in: {SNAPD}: made to fail"),
    "no Multipass": ("Exec[runnerd-host-multipass]", "^snap install", f"stand-in: {INSTALL}: made to fail"),
    "no hold": ("Exec[runnerd-host-multipass-hold]", "^snap refresh", f"stand-in: {HOLD}: made to fail"),
    "multipassd doesn't answer": ("Exec[runnerd-host-multipassd]", "^multipass list$", "multipass list: made to fail"),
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


class Scenarios:
    """
    What happens to the hosts.

    :param docker: The Docker client.
    """

    def __init__(self, docker: Docker) -> None:
        self._docker = docker

    def converge(self) -> Hosts:
        """
        Runs every scenario, all at the same time.

        :return: The hosts, once every scenario has ended.
        """
        scenarios = [
            self.failing,
            self.interrupted,
            self.mismatched,
            self.new,
            self.older_fact,
            self.overtaken,
            self.shipped,
            self.silent,
            self.stopped,
            self.unanswered,
        ]
        with ThreadPoolExecutor(len(scenarios)) as pool:
            return {scenario.__name__: pool.submit(scenario) for scenario in scenarios}

    def failing(self) -> Converged:
        """
        A host on which every step fails once, one after the other. Each time, Puppet runs until the step that is
        broken; then it is mended, and the next one breaks. At the end Puppet runs with nothing broken.

        :return: The host.
        """
        host = Host(self._docker, FACT)
        # Otherwise the step would wait five minutes for an answer, and take none from a daemon younger than 20 s.
        profile = "/world/modules/profile"
        host.sh(f"sed -i 's/_answers}} 300/_answers}} 15/' {profile}/manifests/runnerd_host/slots.pp")
        host.sh(f"sed -i s/SETTLED_SECONDS=20/SETTLED_SECONDS=3/ {profile}/files/runnerd_host/multipassd-answers.sh")
        runs = []
        for _, how, _ in FAILURES.values():
            if isinstance(how, str):
                host.fail(how)
                runs.append(host.puppet())
                host.fail("")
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

    def interrupted(self) -> Converged:
        """
        A host with the slots of its image, whose third one goes. Puppet runs while runnerd waits for systemd to start
        it again after a crash, while it stops, and once it has stopped. Then with the slot back. At last the slot goes
        again, and the Auto Scaling group ends the host: Puppet runs while runnerd drains, and after that.

        :return: The host. Its runs by name are in the notes, with systemd's jobs and runnerd's state after them.
        """
        host = Host(self._docker, FACT)
        host.ship_slots()
        notes: Dict[str, object] = {"first": host.puppet()}

        host.sh(TAKE_A_SLOT)
        # systemd starts it again after 30 s.
        host.sh("systemctl kill --signal=KILL runnerd.service; sleep 1")
        notes["crashed"] = host.puppet()
        host.sh("systemctl start runnerd.service; sleep 1")
        host.sh(BEGIN_A_STOP)
        notes["stopping"] = host.puppet()
        notes["after the stop"] = host.end_the_stop()
        notes["stopped"] = host.puppet()
        host.sh(BRING_IT_BACK)
        notes["whole again"] = host.puppet()

        host.sh(f"{TAKE_A_SLOT}; touch {TERMINATING}")
        host.sh(BEGIN_A_STOP)
        notes["draining"] = host.puppet()
        notes["after the drain"] = host.end_the_stop()
        notes["drained"] = host.puppet()
        return Converged(host, [run for run in notes.values() if isinstance(run, Run)], notes)

    def mismatched(self) -> Converged:
        """
        A host whose image shipped three slots. The fact asks for four, twice. Then for three, first a snapshot short.

        :return: The host. In the notes, its files before the first run and after each.
        """
        host = Host(self._docker, FACT)
        host.ship_slots()
        listed = "find /root/runnerd /world/vms /etc/{runnerd,systemd,apt} $(compgen -G '/var/lib/runnerd*') | sort"
        files, runs, snapshot = [host.sh(listed)], [], "/world/vms/runnerd-2/clean"
        for slots, change in ((4, "true"), (4, "true"), (3, f"rm {snapshot}"), (3, f"touch {snapshot}")):
            host.set_fact({**FACT, "slots": slots})
            host.sh(change)
            runs.append(host.puppet())
            files.append(host.sh(listed))
        return Converged(host, runs, {"files": files})

    def new(self) -> Converged:
        """
        A new host: Puppet runs twice, then a third time with another commit of runnerd for the pin.

        :return: The host.
        """
        host = Host(self._docker, FACT)
        runs = [host.puppet()]
        notes: Dict[str, object] = {"starts": host.starts}
        runs.append(host.puppet())
        host.sh(f"sed -i s/{COMMIT}/{OLDER_COMMIT}/ /world/modules/profile/manifests/runnerd_host.pp")
        runs.append(host.puppet())
        notes["starts at the end"] = host.starts
        return Converged(host, runs, notes)

    def older_fact(self) -> Converged:
        """
        A host that has to make its slots, with the older fact. Then with every key but the bucket, with a bucket that
        is null, and with an empty one.

        :return: The host.
        """
        host = Host(self._docker, OLDER_FACT)
        runs = []
        without = {key: value for key, value in FACT.items() if key != "slot_image_bucket"}
        for fact in (OLDER_FACT, without, {**without, "slot_image_bucket": None}, {**without, "slot_image_bucket": ""}):
            host.set_fact(fact)
            runs.append(host.puppet())
        return Converged(host, runs, {})

    def overtaken(self) -> Converged:
        """
        A host with the slots of its image, on which a stop of runnerd begins while Puppet is at its start:

        - "seen up": right after Puppet has seen that runnerd is up. A slot has gone before;
        - "seen whole": right after Puppet has seen every slot of a runnerd that is down. Somebody else starts it, stops
          it, and a slot goes;
        - "seen whole, terminating": the same, by the Auto Scaling group, which ends the host.

        :return: The host. Its runs by name are in the notes, with systemd's jobs and runnerd's state after them.
        """
        host = Host(self._docker, FACT)
        host.ship_slots()
        notes: Dict[str, object] = {"first": host.puppet()}
        host.sh(TAKE_A_SLOT)
        host.write("/world/after-the-start", BEGIN_A_STOP)
        notes["seen up"] = host.puppet()
        notes["after seen up"] = host.end_the_stop()

        host.sh(BRING_IT_BACK)
        start = "systemctl start runnerd.service; sleep 1"
        host.write("/world/after-the-look", f"{start}; {BEGIN_A_STOP}; {TAKE_A_SLOT}")
        notes["seen whole"] = host.puppet()
        notes["after seen whole"] = host.end_the_stop()
        notes["the next run"] = host.puppet()

        host.sh(BRING_IT_BACK)
        host.write("/world/after-the-look", f"{start}; touch {TERMINATING}; {BEGIN_A_STOP}; {TAKE_A_SLOT}")
        notes["seen whole, terminating"] = host.puppet()
        notes["after seen whole, terminating"] = host.end_the_stop()
        return Converged(host, [run for run in notes.values() if isinstance(run, Run)], notes)

    def shipped(self) -> Converged:
        """
        A host whose image shipped the slots, with the older fact: two runs. Then the newer fact, and another run.

        :return: The host.
        """
        host = Host(self._docker, OLDER_FACT)
        host.ship_slots()
        notes: Dict[str, object] = {"files": host.sh("find /root/runnerd /world/vms /usr/local/sbin -type f | sort")}
        runs = [host.puppet()]
        notes["config"] = host.json("/etc/runnerd/runnerd.json")
        notes["starts"] = host.starts
        runs.append(host.puppet())
        host.set_fact(FACT)
        runs.append(host.puppet())
        notes["starts at the end"] = host.starts
        return Converged(host, runs, notes)

    def silent(self) -> Converged:
        """
        A host with the slots of its image, on which Multipass doesn't answer, and then does.

        :return: The host.
        """
        host = Host(self._docker, FACT)
        host.ship_slots()
        host.shorten_the_wait_for_an_answer()
        host.fail("^multipass list")
        runs = [host.puppet()]
        host.fail("")
        runs.append(host.puppet())
        return Converged(host, runs, {})

    def stopped(self) -> Converged:
        """
        A host that has made its slots, whose third one goes. Puppet runs while runnerd is up, and once it has been
        stopped. Then with a slot that lacks its snapshot, with a Multipass that doesn't answer, and with every slot.

        :return: The host. Its runs by name are in the notes.
        """
        host = Host(self._docker, FACT)
        host.shorten_the_wait_for_an_answer()
        runs = {"new": host.puppet()}
        host.sh("mv /world/vms/runnerd-3 /world/away")
        runs["up"] = host.puppet()
        host.sh("systemctl stop runnerd.service")
        runs["a slot short"] = host.puppet()
        host.sh("mv /world/away /world/vms/runnerd-3; mv /world/vms/runnerd-2/clean /world/away")
        runs["a snapshot short"] = host.puppet()
        host.sh("mv /world/away /world/vms/runnerd-2/clean")
        host.fail("^multipass list --snapshots")
        runs["no answer"] = host.puppet()
        host.fail("")
        runs["whole again"] = host.puppet()
        return Converged(host, list(runs.values()), dict(runs))

    def unanswered(self) -> Converged:
        """
        A new host whose Multipass answers until the host has its image, and then can't list the slots: two runs. Then
        it can.

        :return: The host.
        """
        host = Host(self._docker, FACT)
        host.shorten_the_wait_for_an_answer()
        host.fail("^multipass list --snapshots")
        runs = [host.puppet(), host.puppet()]
        host.fail("")
        runs.append(host.puppet())
        return Converged(host, runs, {})


@pytest.fixture(name="hosts", scope="session")
def _hosts() -> Iterator[Hosts]:
    """
    :return: Of each scenario, by its name, the host as it is at the scenario's end.
    """
    docker = Docker()
    try:
        docker.build(HERE)
        yield Scenarios(docker).converge()
    finally:
        docker.remove_containers()


class TestNewHost:
    """A host that boots an ordinary Ubuntu image."""

    @pytest.fixture(name="new")
    def _new(self, hosts: Hosts) -> Converged:
        """
        :param hosts: Every host.
        :return: The new host.
        """
        return hosts["new"].result()

    def test_it_ends_with_runnerd_serving(self, new: Converged) -> None:
        """The first run succeeds, and leaves runnerd enabled and running."""
        assert new.runs[0].code == 2, new.runs[0].output
        assert new.host.runnerd_is_up

    def test_the_steps_come_in_the_readmes_order(self, new: Converged) -> None:
        """Each step runs once, and runnerd starts last."""
        assert new.runs[0].actions == NEW_HOST

    def test_a_second_run_does_nothing(self, new: Converged) -> None:
        """Nothing is done to the host, and Puppet reports no change."""
        assert (new.runs[1].code, new.runs[1].actions) == (0, []), new.runs[1].output

    def test_a_new_pin_changes_nothing(self, new: Converged) -> None:
        """The host keeps the runnerd it has."""
        assert (new.runs[2].code, new.runs[2].actions) == (0, []), new.runs[2].output
        assert new.host.sh("cat /root/runnerd/.git/HEAD").strip() == COMMIT

    def test_no_run_restarts_a_service(self, new: Converged) -> None:
        """The three services are the processes that the first run left."""
        assert new.notes["starts at the end"] == new.notes["starts"]

    def test_multipassd_had_restarted_by_itself_before_the_first_vm(self, new: Converged) -> None:
        """The stand-in restarts once after its install, as the real one does, and the host waited that out."""
        assert new.host.sh("cat /world/daemon").splitlines() == [
            "multipassd started",
            "multipassd started",
            "the names' check launches its VM",
        ]

    def test_the_slots(self, new: Converged) -> None:
        """Three, each with its snapshot."""
        assert new.host.slots == SLOTS

    def test_the_configs(self, new: Converged) -> None:
        """The image is made from base.yaml with the pool's contents, and the slots from the image."""
        image, runnerd = new.host.json("/etc/runnerd/image.json"), new.host.json("/etc/runnerd/runnerd.json")
        assert (image["cloud_init"], image["slots"], image["disk"]) == ("/root/runnerd/base.yaml", 1, "30G")
        assert "image" not in image
        contents = ("packages", "apt_repositories", "prepull_images")
        assert {key: image[key] for key in contents} == {key: FACT[key] for key in contents}
        assert runnerd["image"] == f"file://{SLOT_IMAGE}"
        assert (runnerd["cloud_init"], runnerd["slots"], runnerd["disk"]) == ("/root/runnerd/slot.yaml", 3, "30G")
        assert not set(contents) & set(runnerd)

    def test_the_rules_unit_holds_multipassd(self, new: Converged) -> None:
        """Enabled, the rules' unit is one that multipassd requires: no slot runs without the rules."""
        assert "runnerd-slot-rules.service" in new.host.sh(f"systemctl show --property=Requires {MULTIPASSD}")

    def test_a_step_that_takes_too_long_says_so(self, new: Converged) -> None:
        """With what the command printed until then, in ASCII, and with timeout(1)'s exit code."""
        script = "/world/modules/profile/files/runnerd_host/run-step.sh"
        done = new.host.ask(f"bash {script} 1 bash -c 'echo half a caf\u00e9; sleep 60'")
        assert (done.returncode, done.stdout.splitlines()) == (
            124,
            ["half a caf??", "run-step.sh: ended after 1 s: bash -c echo half a caf\u00e9; sleep 60"],
        )
        assert new.host.ask(f"bash {script} 9 bash -c 'echo no; exit 3'").returncode == 3

    def test_a_steps_output_is_what_a_terminal_ends_up_showing(self, new: Converged) -> None:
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
    def _failing(self, hosts: Hosts) -> Converged:
        """
        :param hosts: Every host.
        :return: The host on which every step fails once.
        """
        return hosts["failing"].result()

    @pytest.mark.parametrize("failure", FAILURES)
    def test_a_step_that_fails_stops_the_run(self, failing: Converged, failure: str) -> None:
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

    def test_what_is_done_isnt_done_again(self, failing: Converged) -> None:
        """
        Over all the runs: each step ran until it had worked, and never after. The names' check, the image and the
        build are each asked for twice, once in vain.
        """
        actions = failing.host.actions
        expected = [
            *[SNAPD] * 2, *[INSTALL] * 2, *[HOLD] * 2, *[CLONE] * 2, *[CHECKOUT] * 3, RULES[0],
            *RULES, *[NAMES] * 2, *[GET_IMAGE] * 2, *[BUILD] * 2, RUN,
        ]  # fmt: skip
        assert actions == expected

    def test_a_slot_without_its_snapshot_is_made_again(self, failing: Converged) -> None:
        """The failed build left one, which a build without --force would take for built."""
        assert "runnerd-2" in failing.notes["vms"]
        assert failing.host.slots == SLOTS

    def test_the_last_run_ends_with_runnerd_serving(self, failing: Converged) -> None:
        """Once nothing is broken any more."""
        assert failing.runs[-1].code == 2, failing.runs[-1].output
        assert failing.host.runnerd_is_up


class TestShippedSlots:
    """A host whose image has it all, with an older runnerd and without qemu-utils."""

    @pytest.fixture(name="shipped")
    def _shipped(self, hosts: Hosts) -> Converged:
        """
        :param hosts: Every host.
        :return: The host whose image shipped the slots.
        """
        return hosts["shipped"].result()

    def test_runnerd_starts_and_nothing_else_is_done(self, shipped: Converged) -> None:
        """With the older fact, which has none of the slot image's keys."""
        assert shipped.runs[0].code == 2, shipped.runs[0].output
        assert shipped.runs[0].actions == [RUN]
        assert shipped.host.runnerd_is_up

    def test_the_config_is_todays(self, shipped: Converged) -> None:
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

    def test_later_runs_change_nothing(self, shipped: Converged) -> None:
        """The second one with the same fact, the third one with every key."""
        for run in shipped.runs[1:]:
            assert (run.code, run.actions) == (0, []), run.output
        assert shipped.notes["starts at the end"] == shipped.notes["starts"]

    def test_what_the_image_has_stays(self, shipped: Converged) -> None:
        """No package, no config of an image, no slot image, and no file of the clone's, more or less."""
        assert shipped.host.ask("dpkg-query --status qemu-utils").returncode != 0
        made = "/etc/runnerd/image.json /var/lib/runnerd-host /var/snap/multipass/common/*"
        assert shipped.host.ask(f"ls -d {made}").stdout == ""
        after = shipped.host.sh("find /root/runnerd /world/vms /usr/local/sbin -type f | sort")
        assert set(after.split()) - set(shipped.notes["files"].split()) == {"/usr/local/sbin/runnerd-drain"}
        assert shipped.host.sh("cat /root/runnerd/.git/HEAD").strip() == OLDER_COMMIT


class TestStoppedHost:
    """A host that has made its slots, and then lacks one while runnerd is up or stopped."""

    @pytest.fixture(name="stopped")
    def _stopped(self, hosts: Hosts) -> Dict[str, Run]:
        """
        :param hosts: Every host.
        :return: The host's Puppet runs, by name.
        """
        return hosts["stopped"].result().notes

    def test_a_host_whose_runnerd_is_up_is_left_alone(self, stopped: Dict[str, Run]) -> None:
        """Whatever its slots are: they are runnerd's."""
        up = stopped["up"]
        assert (up.code, up.actions, up.runnerd) == (0, [], ["active", "enabled"]), up.output

    @pytest.mark.parametrize("name, slot", [("a slot short", "runnerd-3"), ("a snapshot short", "runnerd-2")])
    def test_runnerd_isnt_started_again_without_a_slot(self, stopped: Dict[str, Run], name: str, slot: str) -> None:
        """Puppet's log names the slot that isn't there or lacks its snapshot, and nothing is built."""
        run = stopped[name]
        assert (run.code, run.actions, run.runnerd) == (4, [], ["inactive", "enabled"]), run.output
        assert f"runnerd isn't started: this host lacks {slot}, or its snapshot 'clean'" in run.output
        assert any(START in line for line in run.errors), run.errors

    def test_runnerd_isnt_started_again_when_nobody_knows(self, stopped: Dict[str, Run]) -> None:
        """Puppet's log has what Multipass said."""
        run = stopped["no answer"]
        assert (run.code, run.actions, run.runnerd) == (4, [], ["inactive", "enabled"]), run.output
        assert "stand-in: multipass list --snapshots --format csv: made to fail" in run.output
        assert any(START in line for line in run.errors), run.errors

    def test_runnerd_starts_again_with_every_slot(self, stopped: Dict[str, Run]) -> None:
        """Nothing else is done."""
        run = stopped["whole again"]
        assert (run.code, run.actions, run.runnerd) == (2, [RUN], ["active", "enabled"]), run.output


class TestInterruptedHost:
    """A host with the slots of its image, which lacks one while runnerd is neither up nor down."""

    @pytest.fixture(name="interrupted")
    def _interrupted(self, hosts: Hosts) -> Converged:
        """
        :param hosts: Every host.
        :return: The host, with its Puppet runs by name in the notes.
        """
        return hosts["interrupted"].result()

    def test_a_crashed_runnerd_isnt_started_without_a_slot(self, interrupted: Converged) -> None:
        """Puppet takes one that systemd is about to start again for stopped, and would start it at once."""
        run = interrupted.notes["crashed"]
        assert (run.code, run.actions, run.runnerd) == (4, [], ["activating", "enabled"]), run.output
        assert LACKS_A_SLOT in run.output

    def test_no_start_is_queued_while_runnerd_stops(self, interrupted: Converged) -> None:
        """Puppet takes a runnerd that is stopping for stopped, and systemd would keep the start until the stop ends."""
        run = interrupted.notes["stopping"]
        assert (run.code, run.actions, run.runnerd) == (4, [], ["deactivating", "enabled"]), run.output
        assert "runnerd isn't started: it is stopping" in run.output
        assert any(START in line for line in run.errors), run.errors
        assert interrupted.notes["after the stop"] == ["stop", "inactive"]

    def test_after_the_stop_the_slots_decide(self, interrupted: Converged) -> None:
        """Puppet doesn't start runnerd without the slot, and does with it."""
        run = interrupted.notes["stopped"]
        assert (run.code, run.actions, run.runnerd) == (4, [], ["inactive", "enabled"]), run.output
        assert LACKS_A_SLOT in run.output
        run = interrupted.notes["whole again"]
        assert (run.code, run.actions, run.runnerd) == (2, [RUN], ["active", "enabled"]), run.output

    def test_a_terminating_host_is_left_alone(self, interrupted: Converged) -> None:
        """While runnerd drains, and after that. Its lack of a slot is no error, and systemd skips runnerd's start."""
        for name, state in (("draining", "deactivating"), ("drained", "inactive")):
            run = interrupted.notes[name]
            assert (run.errors, run.actions, run.runnerd) == ([], [], [state, "enabled"]), run.output
        assert interrupted.notes["after the drain"] == ["stop", "inactive"]


class TestOvertakenHost:
    """A host on which a stop of runnerd begins while Puppet is at its start."""

    @pytest.fixture(name="overtaken")
    def _overtaken(self, hosts: Hosts) -> Converged:
        """
        :param hosts: Every host.
        :return: The host, with its Puppet runs by name in the notes.
        """
        return hosts["overtaken"].result()

    def test_a_runnerd_that_was_up_isnt_started_later_in_the_run(self, overtaken: Converged) -> None:
        """That it was up is why nobody looked for its slots."""
        run = overtaken.notes["seen up"]
        assert (run.errors, run.actions, run.runnerd) == ([], [], ["deactivating", "enabled"]), run.output
        assert overtaken.notes["after seen up"] == ["stop", "inactive"]

    def test_a_start_after_the_look_doesnt_wait_for_a_stop(self, overtaken: Converged) -> None:
        """systemd refuses it, and Puppet's log says so. The one start is the test's. The next run looks again."""
        run = overtaken.notes["seen whole"]
        assert (run.code, run.actions, run.runnerd) == (4, [RUN], ["deactivating", "enabled"]), run.output
        assert "runnerd.service has 'stop' job queued" in run.output
        assert overtaken.notes["after seen whole"] == ["stop", "inactive"]
        run = overtaken.notes["the next run"]
        assert (run.code, run.actions, run.runnerd) == (4, [], ["inactive", "enabled"]), run.output
        assert LACKS_A_SLOT in run.output

    def test_a_host_that_begins_to_terminate_is_left_alone(self, overtaken: Converged) -> None:
        """The refused start is no error there."""
        run = overtaken.notes["seen whole, terminating"]
        assert (run.errors, run.actions, run.runnerd) == ([], [RUN], ["deactivating", "enabled"]), run.output
        assert overtaken.notes["after seen whole, terminating"] == ["stop", "inactive"]


class TestUnansweredHost:
    """A new host whose Multipass can't list the slots, from right after the image's step."""

    @pytest.fixture(name="unanswered")
    def _unanswered(self, hosts: Hosts) -> Converged:
        """
        :param hosts: Every host.
        :return: The new host whose Multipass can't list the slots.
        """
        return hosts["unanswered"].result()

    def test_runnerd_isnt_started_when_nobody_knows(self, unanswered: Converged) -> None:
        """Nothing is built either: only a slot that is known to be missing is made. The log has Multipass's error."""
        run = unanswered.runs[0]
        assert run.actions == NEW_HOST[: NEW_HOST.index(BUILD)]
        assert run.code == 6, run.output
        assert run.runnerd == ["inactive", "disabled"]
        assert "stand-in: multipass list --snapshots --format csv: made to fail" in run.output
        assert any(START in line for line in run.errors), run.errors

    def test_the_next_run_doesnt_start_it_either(self, unanswered: Converged) -> None:
        """It has no catalog: it can't tell whether the host has to make its slots."""
        run = unanswered.runs[1]
        assert (run.code, run.actions, run.runnerd) == (1, [], ["inactive", "disabled"]), run.output
        assert "stand-in: multipass list --snapshots --format csv: made to fail" in run.output

    def test_with_an_answer_the_slots_are_made(self, unanswered: Converged) -> None:
        """And then runnerd starts."""
        assert unanswered.runs[2].code == 2, unanswered.runs[2].output
        assert unanswered.runs[2].actions == [BUILD, RUN]
        assert unanswered.host.slots == SLOTS
        assert unanswered.host.runnerd_is_up


class TestOtherHosts:
    """Hosts that Puppet refuses."""

    def test_a_host_that_makes_its_slots_needs_the_bucket(self, hosts: Hosts) -> None:
        """It says so, and does nothing."""
        older, *no_bucket = hosts["older_fact"].result().runs
        assert "has no slot_disk_gb, no slot_image_bucket, no packages, " in older.output
        said = "This host makes its own slots, and its fact 'runnerd' has no slot_image_bucket (file:"
        assert [said in run.output for run in no_bucket] == [True] * 3, no_bucket[1].output
        for run in (older, *no_bucket):
            assert (run.code, run.actions, run.runnerd) == (1, [], ["inactive"])

    def test_an_image_ships_all_the_slots_or_none(self, hosts: Hosts) -> None:
        """Otherwise Puppet says what doesn't match, and changes nothing. With the slots, runnerd starts."""
        mismatched = hosts["mismatched"].result()
        *refused, whole = mismatched.runs
        for run, lacks in zip(refused, ["runnerd-4", "runnerd-4", "runnerd-2"]):
            assert (run.code, run.actions, run.runnerd) == (1, [], ["inactive", "disabled"]), run.output
            assert f"lacks {lacks}, or its snapshot 'clean'. An image has to have every slot" in run.output
        before, *after, _ = mismatched.notes["files"]
        assert after == [before, before, before.replace("/world/vms/runnerd-2/clean\n", "")]
        assert (whole.code, whole.actions) == (2, [RUN]), whole.output

    def test_a_multipass_that_doesnt_answer_isnt_a_new_host(self, hosts: Hosts) -> None:
        """Puppet says that it can't tell, and starts nothing. With an answer, it sees the slots."""
        silent, answering = hosts["silent"].result().runs
        assert silent.code == 1
        assert "can't tell whether this host has its slots: multipass list --snapshots fails" in silent.output
        assert "multipass list --snapshots --format csv: made to fail" in silent.output
        assert (silent.actions, silent.runnerd) == ([], ["inactive", "disabled"])
        assert (answering.code, answering.actions) == (2, [RUN]), answering.output


def test_the_three_trees_are_the_same() -> None:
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
