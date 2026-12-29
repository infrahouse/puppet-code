# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This repository contains Puppet code for managing infrastructure at InfraHouse. 
It follows a role-profile pattern with support for multiple environments (production, development, sandbox) 
and is packaged as Debian packages for deployment.

## Architecture

### Role-Profile Pattern

The codebase uses the standard Puppet role-profile pattern:

- **Roles** (`modules/role/manifests/*.pp`): Business logic layer that defines what a server
  does (e.g., webserver, jumphost, github_runner). Each role includes one or more profiles.
- **Profiles** (`modules/profile/manifests/*.pp`): Technical implementation layer that
  configures specific technologies (e.g., docker, ntp, postfix, elastic). Profiles can
  include other profiles.
- **Base Profile** (`modules/profile/manifests/base.pp`): Included by all roles, sets up
  fundamental system configuration including NTP, repos, packages, InfraHouse toolkit,
  Puppet apply, swap, accounts, and sudo.

### Environment Structure

Three environments with identical structure:
- `environments/production/`
- `environments/development/`
- `environments/sandbox/`

Each environment contains:
- `manifests/site.pp`: Entry point that uses `lookup('classes', {merge => unique}).include`
  to load classes from Hiera
- `hiera.yaml`: Hierarchical data lookup configuration
- `data/`: Hiera data files organized by role name and node certname

### Hiera Hierarchy

Data is looked up in this order:
1. Per-role data: `%{::puppet_role}.yaml`
2. Per-node data: `nodes/%{::trusted.certname}.yaml`
3. Common data: `common.yaml`

## Development Workflow

### Testing and Linting

Run Puppet lint before committing:
```bash
puppet-lint --fail-on-warnings modules/profile
puppet-lint --fail-on-warnings modules/role
puppet-lint --fail-on-warnings environments/development/modules/profile
puppet-lint --fail-on-warnings environments/sandbox/modules/profile
```

The pre-commit hook (`hooks/pre-commit`) automatically:
- Runs puppet-lint on all modules with `--fail-on-warnings`
- Bumps the package version in `debian/changelog`
- Stages the changelog for commit

### Git Hooks

Install git hooks:
```bash
make hooks
```

This creates a symlink from `.git/hooks/pre-commit` to `hooks/pre-commit`.

### Testing Puppet Code Locally

Apply Puppet code locally (requires `ih-puppet` installed):
```bash
make test-puppet
```

This runs:
```bash
sudo ih-puppet \
    --root-directory /home/$(USER)/code/puppet-code \
    --environment $(PUPPET_ENV) \
    --environmentpath {root_directory}/environments \
    --hiera-config {root_directory}/environments/{environment}/hiera.yaml \
    --module-path {root_directory}/environments/{environment}/modules:{root_directory}/modules apply
```

### Running the Tests

`profile::runnerd_host`, `profile::github_runner`'s CloudWatch agent, the shared `profile::cloudwatch_agent`, and the
roles `runnerd_host` and `github_runner` have rspec-puppet tests. The runnerd host's drain script has a pytest suite in
`tests/runnerd_drain`, with stand-ins for `curl`, `systemctl` and `aws`:
```bash
make test-spec   # needs Ruby 3.2 and Bundler
make test-drain  # needs pytest
```
What `ih-github runnerd-host` does on a host is tested in infrahouse-toolkit, where its code is.

No Makefile target may be named `test` or `check`: debhelper would run it in the package's build.

These classes, their files, templates and specs are the same in the three profile trees (`modules/profile` and the
development and sandbox environments' `modules/profile`). Change them together.

When the rendered config of the CloudWatch agent changes, the agent restarts on every host of that role once the package
arrives. The specs hold the configs of `github_runner`, `jumphost`, `openvpn_server` and `terraformer` to a digest, byte
for byte: a digest is changed only when that is what the change is for. The one of `runnerd_host` they compare as parsed
JSON, so a change of its white space alone passes there, and restarts the agent all the same.

### Building Packages

Build a Debian package:
```bash
make package
# or for specific OS version:
OS_VERSION=noble make package
```

The package script (`support/package.sh`) creates an upstream tarball and builds the .deb
package using `debuild`.

### Running in Docker

Start a container for testing:
```bash
make docker
```

### Version Management

Bump version in changelog:
```bash
make bumpversion
```

This uses a Docker container to run `dch` (Debian changelog tool).

## CI/CD

Both call infrahouse/workflows' `debian-package.yml` at `v1` (its README documents it), which runs this
repository's Makefile on `ubuntu-24.04` for `noble`: `make install-infrahouse-repo`, `make bootstrap`, then
`OS_VERSION=noble make package`. `make bootstrap` installs everything the build needs beyond the runner image;
`build-essential` is there because `debuild` requires it and the image lacks it. A change to the build belongs in the
Makefile, not in the workflows.

### Continuous Integration (CI.yml)

Triggered on pull requests to `main`: builds the package, without AWS and without publishing (`publish: false`).

### Continuous Deployment (CD.yml)

Triggered on push to `main` or manual workflow dispatch: builds the package, then, with the role
`ih-tf-puppet-code-github`, publishes it with `ih-s3-reprepro includedeb` to the `infrahouse-release-noble` APT
repository.

## Installation

### Installing InfraHouse Repository

```bash
make install-infrahouse-repo
```

This adds the InfraHouse GPG key and APT repository source.

### Installing the Package

The package installs to `/opt/puppet-code/` with:
- `environments/`: All environment directories
- `modules/`: Shared modules (role and profile)

## Key Files and Patterns

- `environments/*/manifests/site.pp`: Always uses `lookup('classes', {merge => unique}).include`
  to dynamically load classes from Hiera
- `environments/*/data/*.yaml`: Role-specific Hiera data that defines which classes to include
- `modules/profile/manifests/base.pp`: Core profile included by all roles, installs Ruby gems
  (json, aws-sdk-core, aws-sdk-secretsmanager) for Puppet
- Pre-commit hook always bumps version, so commits to main automatically increment the package
  version

## Available Roles

Roles define server types:
- `base`: Base configuration only
- `webserver`: Web server
- `jumphost`: SSH bastion host
- `github_runner`: GitHub Actions runner
- `ecsnode`: AWS ECS container host
- `mta`: Mail transfer agent
- `terraformer`: Terraform runner
- `openvpn_server`: OpenVPN server
- `runnerd_host`: runnerd host: GitHub Actions runners, a Multipass VM per job
- `elastic_master`: Elasticsearch master node
- `elastic_data`: Elasticsearch data node
- `bookstack`: BookStack wiki
- `infrahouse_github_backup`: GitHub backup service
- `teleport`: Teleport access proxy

## Common Profiles

Key technical profiles:
- `base`: Fundamental system setup (NTP, repos, packages, swap, accounts, sudo)
- `docker`: Docker installation and configuration
- `ntp`: Network time configuration
- `repos`: APT repository configuration
- `packages`: Standard package installation
- `infrahouse_toolkit`: InfraHouse utilities
- `puppet_apply`: Puppet apply wrapper scripts
- `swap`: Swap file configuration
- `letsencrypt`: Let's Encrypt SSL certificates
- `postfix`: Mail server configuration
- `elastic/*`: Elasticsearch components (config, service, TLS, backups, etc.)
- `cloudwatch_agent`: the shared class of AWS's CloudWatch agent, which the roles' own `cloudwatch_agent` classes wrap.
  With `cloudwatch_namespace => false` it ships logs only
- `github_runner/*`: GitHub Actions runner components (user, registration, service, CloudWatch agent)
- `github_runner::cloudwatch_agent`: ships the runner host's logs and metrics, disk use per host and per Auto Scaling
  group among them. The fact `github_runner` turns it on, with the log group in `cloudwatch_log_group`. Its header is
  the contract with terraform-aws-actions-runner
- `runnerd_host`: writes the settings of infrahouse-toolkit's `ih-github runnerd-host`, from the host's `runnerd` fact,
  and calls it. That command installs Multipass and runnerd, makes the host's slots and starts runnerd. Never a restart
  of runnerd, its rules' unit or multipassd: the catalog has no resource for them, on purpose, and nothing may notify
  the call. Changed settings and a new `runnerd_commit` reach new hosts only
- `runnerd_host/*`: the drain on the Auto Scaling group's termination, and the release repository's one source
- `runnerd_host::cloudwatch_agent`: ships the host's logs, the bootstrap's output and syslog among them, to its pool's
  CloudWatch log group, and no metric. The `runnerd` fact turns it on, with the log group in `cloudwatch_log_group`. The
  agent runs before the call to `ih-github runnerd-host`, so a host whose call fails leaves its reasons in the group.
  Its header is the contract with terraform-aws-actions-runner, and names the failures that don't get there
