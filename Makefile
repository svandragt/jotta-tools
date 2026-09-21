# Not ~/bin: that is a symlink into the synced folder on some machines, which
# turns installing into publishing to every host. Keep ExecStart in the service
# unit pointing at the same place if you change this.
BIN := $(HOME)/.local/bin
UNITS := $(HOME)/.config/systemd/user
TOPIC_FILE := $(HOME)/.config/jotta-canary/topic

.PHONY: install uninstall test check check-canary status

install: $(TOPIC_FILE)
	install -D -m 755 jotta-canary $(BIN)/jotta-canary
	install -D -m 644 jotta-canary.service jotta-canary.timer -t $(UNITS)
	systemctl --user daemon-reload
	systemctl --user enable --now jotta-canary.timer
	@# Symlinked, not copied: jotta-buddy is read by hand, so edits in the clone
	@# should take effect without reinstalling. The timer runs jotta-canary
	@# unattended, which is why that one is a copy the clone cannot change.
	mkdir -p $(BIN)
	ln -sfn $(CURDIR)/jotta-buddy $(BIN)/jotta-buddy

$(TOPIC_FILE):
	@echo "Missing $@. Write your ntfy topic to it first:"
	@echo "  mkdir -p $(dir $@) && echo YOUR-TOPIC > $@"
	@exit 1

uninstall:
	systemctl --user disable --now jotta-canary.timer
	rm -f $(BIN)/jotta-canary $(BIN)/jotta-buddy $(UNITS)/jotta-canary.service $(UNITS)/jotta-canary.timer
	systemctl --user daemon-reload

test:
	$(BIN)/jotta-canary --test

# The canary's confirm loop is what stops a self-clearing jottad stall from
# paging the phone, and neither of its branches can be verified by reading it:
# one needs an upload that lands late, the other one that never lands. Both are
# 10-25 minutes in real life, so canary-check stubs jotta-cli and cuts the
# timings. It stubs curl too, so a red check cannot page anyone.
check-canary:
	@sh -n jotta-canary && echo "ok    canary syntax"
	@./canary-check

# The refresh loop re-execs jotta-buddy under watch(1), which has two ways to go
# wrong that reading the script will not show you: it can recurse, and it can eat
# the exit code the canary gates on. script(1) fakes the terminal the branch turns on.
check: check-canary
	@sh -n jotta-buddy && echo "ok  syntax"
	@./jotta-buddy --once >/dev/null && echo "ok  --once exits 0"
	@# The sync root is interpolated into an ERE, so escaping it with a class that
	@# includes / made grep warn "stray \\ before /" once per slash, twice a run.
	@# Any warning on stderr means a pattern is being built wrong; assert silence.
	@test -z "$$(./jotta-buddy --once 2>&1 >/dev/null)" && \
		echo "ok  no warnings on stderr" || \
		{ echo "FAIL  jotta-buddy wrote to stderr: $$(./jotta-buddy --once 2>&1 >/dev/null)"; exit 1; }
	@test "$$(./jotta-buddy | grep -c 'jotta buddy')" = 1 && \
		echo "ok  no terminal, one report, no watch"
	@# A broken jq path would drop a whole subsystem silently, and a missing verdict
	@# reads as "nothing to report" rather than "never checked".
	@test "$$(./jotta-buddy --once | grep -cE '^  (sync|backup) ')" = 2 && \
		echo "ok  both subsystem verdicts present"
	@# Generous timeouts: a pass costs a jotta-cli query and four journalctl reads,
	@# so it takes seconds, and the point here is the branch, not the speed.
	@timeout 30 script -qec "./jotta-buddy --once" /dev/null 2>/dev/null | \
		grep -qa '\[2J' && { echo "FAIL  --once re-execs watch, so watch recurses"; exit 1; } || \
		echo "ok  --once never re-execs"
	@# Assert only the attributes that are always on screen. Naming all five failed on a
	@# quiet machine, because yellow needs a stall, a transfer or a retry loop. Comparing
	@# a direct run against a watch run failed too, and worse -- two samples taken seconds
	@# apart on a live daemon legitimately differ, so the check went red on a healthy
	@# tool. Bold is the heading and the group labels, dim is every timestamp, and one of
	@# the three colours is always present because query and action are always coloured.
	@timeout 30 script -qec "./jotta-buddy" /dev/null 2>/dev/null > /tmp/jotta-buddy-check; \
	sgr=$$(grep -oa '\[[0-9;]*m' /tmp/jotta-buddy-check | tr -d '[m' | tr ';' '\n' | sort -u); \
	rm -f /tmp/jotta-buddy-check; \
	for want in 1 2; do \
		printf '%s\n' "$$sgr" | grep -qx "$$want" || \
			{ echo "FAIL  watch dropped SGR $$want"; exit 1; }; \
	done; \
	printf '%s\n' "$$sgr" | grep -qxE '31|32|33' || \
		{ echo "FAIL  watch dropped every colour"; exit 1; }; \
	echo "ok  watch keeps bold, dim and colour"

	@# A transient miss must stay quiet and a repeat one must alert, so drive both
	@# with a stub jotta-cli that never lands the upload and a stub curl that
	@# records the alert instead of sending it. Verified this way rather than by
	@# reading the counter, because the alert is the behaviour that matters.
	@d=$$(mktemp -d); mkdir -p $$d/bin $$d/sync; \
	printf '#!/bin/sh\ncase "$$1" in status) echo "{\\"Sync\\":{\\"RootPath\\":\\"%s\\"}}";; *) echo "nothing found";; esac\n' "$$d/sync" >$$d/bin/jotta-cli; \
	printf '#!/bin/sh\ntouch %s/alerted\n' "$$d" >$$d/bin/curl; \
	chmod +x $$d/bin/jotta-cli $$d/bin/curl; \
	run() { PATH="$$d/bin:$$PATH" XDG_STATE_HOME="$$d/state" UPLOAD_GRACE_SECONDS=0 CONFIRM_DEADLINE_SECONDS=0 ./jotta-canary >/dev/null 2>&1; }; \
	run; test ! -e $$d/alerted || { echo "FAIL  first miss alerted"; rm -rf $$d; exit 1; }; \
	run; test -e $$d/alerted || { echo "FAIL  second miss stayed quiet"; rm -rf $$d; exit 1; }; \
	rm -rf $$d; echo "ok  canary alerts on the second miss, not the first"

	@# A suspend during the grace period must not count as a miss at all, so run the
	@# same never-lands stub twice with a date(1) that jumps an hour mid-run. Two real
	@# misses alert, per the check above, so silence here is the guard working.
	@d=$$(mktemp -d); mkdir -p $$d/bin $$d/sync; \
	printf '#!/bin/sh\ncase "$$1" in status) echo "{\\"Sync\\":{\\"RootPath\\":\\"%s\\"}}";; *) echo "nothing found";; esac\n' "$$d/sync" >$$d/bin/jotta-cli; \
	printf '#!/bin/sh\ntouch %s/alerted\n' "$$d" >$$d/bin/curl; \
	printf '#!/bin/sh\nif [ -e %s/slept ]; then echo 99999; else touch %s/slept; echo 0; fi\n' "$$d" "$$d" >$$d/bin/date; \
	chmod +x $$d/bin/jotta-cli $$d/bin/curl $$d/bin/date; \
	run() { rm -f $$d/slept; PATH="$$d/bin:$$PATH" XDG_STATE_HOME="$$d/state" UPLOAD_GRACE_SECONDS=0 CONFIRM_DEADLINE_SECONDS=0 ./jotta-canary >/dev/null 2>&1; }; \
	run; run; \
	test ! -e $$d/alerted || { echo "FAIL  a suspended run counted as a miss"; rm -rf $$d; exit 1; }; \
	rm -rf $$d; echo "ok  a suspend during the grace period gives no verdict"
	@# Extracted from jotta-buddy rather than restated: a check carrying its own copy of
	@# the comparison keeps passing while the real one rots. The live system cannot drive
	@# this, since reproducing it means taking an address off a working interface.
	@d=$$(mktemp -d); sed -n '/^stale_sources()/,/^}/p' jotta-buddy >$$d/fn.sh; \
	. $$d/fn.sh; \
	test "$$(stale_sources "$$(printf 'fd00::1\nfd00::2')" 'fd00::2')" = 'fd00::1' || \
		{ echo "FAIL  stale_sources missed a departed address"; rm -rf $$d; exit 1; }; \
	test -z "$$(stale_sources 'fd00::2' "$$(printf 'fd00::1\nfd00::2')")" || \
		{ echo "FAIL  stale_sources flagged an address the machine still has"; rm -rf $$d; exit 1; }; \
	test -z "$$(stale_sources 'fd00::1' '')" || \
		{ echo "FAIL  stale_sources called every socket dead when ip(8) returned nothing"; rm -rf $$d; exit 1; }; \
	rm -rf $$d; echo "ok  stale_sources names only departed addresses"
	@# The unit check above proves the comparison; this proves the wiring, which is the
	@# half that regresses silently -- the action row is a priority chain, and a branch
	@# added below this one could quietly outrank it. A stub ip(8) reporting only
	@# loopback makes every real socket look departed without touching the interface.
	@d=$$(mktemp -d); mkdir -p $$d/bin; \
	printf '#!/bin/sh\necho "1: lo inet 127.0.0.1/8 scope host lo"\n' >$$d/bin/ip; \
	chmod +x $$d/bin/ip; \
	out=$$(PATH="$$d/bin:$$PATH" ./jotta-buddy --once 2>/dev/null); rm -rf $$d; \
	printf '%s\n' "$$out" | grep -q '^  sockets ' || \
		{ echo "FAIL  no sockets row when every source address is gone"; exit 1; }; \
	printf '%s\n' "$$out" | grep -q '^  action .*departed address' || \
		{ echo "FAIL  a departed address did not reach the action row"; exit 1; }; \
	echo "ok  a departed address reaches both the sockets row and the action"

status:
	systemctl --user list-timers jotta-canary.timer
	@# systemctl status exits 3 when the unit is simply not running.
	-systemctl --user status jotta-canary.service --no-pager
