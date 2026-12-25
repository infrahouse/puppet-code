.DEFAULT_GOAL := help

define BROWSER_PYSCRIPT
import os, webbrowser, sys

from urllib.request import pathname2url

webbrowser.open("docs/_build/html/index.html")
endef
export BROWSER_PYSCRIPT

define PRINT_HELP_PYSCRIPT
import re, sys

for line in sys.stdin:
	match = re.match(r'^([a-zA-Z_-]+):.*?## (.*)$$', line)
	if match:
		target, help = match.groups()
		print("%-20s %s" % (target, help))
endef
export PRINT_HELP_PYSCRIPT

BROWSER := python -c "$$BROWSER_PYSCRIPT"
OS_VERSION ?= noble
# Not :=, which would run sudo at every make, whatever the target.
PUPPET_ENV = $(shell sudo /opt/puppetlabs/bin/facter -p puppet_environment)
PWD := $(shell pwd)
INSTALL_DIR = "/opt/puppet-code"

help:
	@python -c "$$PRINT_HELP_PYSCRIPT" < $(MAKEFILE_LIST)

.PHONY: hooks
hooks:  ## Instance git hooks
	test -L .git/hooks/pre-commit || ln -fs ../../hooks/pre-commit .git/hooks/pre-commit

bootstrap:  ## Install dependencies
	apt-get -y install build-essential \
		devscripts \
		debhelper

all:
	@echo "Nothing to build"

install: ## Install the code
	mkdir -p "${DESTDIR}${INSTALL_DIR}"
	cp -R environments "${DESTDIR}${INSTALL_DIR}"; find "${DESTDIR}${INSTALL_DIR}/environments/" -type f -exec chmod 644 {} \;
	cp -R modules "${DESTDIR}${INSTALL_DIR}" ; find "${DESTDIR}${INSTALL_DIR}/modules/" -type f -exec chmod 644 {} \;

.PHONY: package
package:  ## Build a deb package
	bash support/package.sh

.PHONY: docker
docker:  ## Run a container
	@docker run -it --rm -v $$PWD:/puppet-code -w /puppet-code ubuntu:noble bash -l


.PHONY: bumpversion
bumpversion:
	@docker run --rm -v $$PWD:/puppet-code \
	-w /puppet-code \
	twindb/ubuntu-debhelper@sha256:0bdd44e6f036974d09bf9c69144256d037f14d47d227bdd45f98e2005f732f99 \
	bash -c "DEBEMAIL=packager@infrahouse.com dch --distribution noble -R 'commit event. see changes history in git log'"

.PHONY: test-puppet
test-puppet:
	sudo ih-puppet \
		--root-directory /home/$(USER)/code/puppet-code \
		--environment $(PUPPET_ENV) \
		--environmentpath {root_directory}/environments \
		--hiera-config {root_directory}/environments/{environment}/hiera.yaml \
		--module-path {root_directory}/environments/{environment}/modules:{root_directory}/modules apply

# Not `test` or `check`: debhelper would run a target of that name in the package's build.
SPEC_MODULES := modules/profile modules/role environments/development/modules/profile environments/sandbox/modules/profile

.PHONY: test-spec
test-spec:  ## Run the modules' rspec-puppet tests
	for module in $(SPEC_MODULES); do \
		(cd $$module && bundle install --quiet && bundle exec rake spec) || exit 1; \
	done

.PHONY: test-drain
test-drain:  ## Run the tests of the runnerd host's drain
	python3 -m pytest tests/runnerd_drain

.PHONY: test-host
test-host:  ## Run the tests of the runnerd host's Puppet profile on hosts in containers
	python3 -m pytest tests/runnerd_host

.PHONY: install-infrahouse-repo
install-infrahouse-repo:
	# Install dependencies
	apt-get update
	apt-get install gpg lsb-release curl
	# Add a GPG public key to verify InfraHouse packages
	mkdir -p /etc/apt/cloud-init.gpg.d/
	curl  -fsSL https://release-$$(lsb_release -cs).infrahouse.com/DEB-GPG-KEY-release-$$(lsb_release -cs).infrahouse.com \
		| gpg --dearmor -o /etc/apt/cloud-init.gpg.d/infrahouse.gpg
	# Add the InfraHouse repository source
	echo "deb [signed-by=/etc/apt/cloud-init.gpg.d/infrahouse.gpg] https://release-$$(lsb_release -cs).infrahouse.com/ $$(lsb_release -cs) main" \
		> /etc/apt/sources.list.d/infrahouse.list
	apt-get update
