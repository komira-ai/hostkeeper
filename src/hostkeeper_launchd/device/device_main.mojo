# The device program of launchd: `release.yml`'s job `macos-device` runs it as root under launchd on a Mac. All of it is in the
# library (`hostkeeper_launchd.device_check`); this file only forwards its arguments and its exit.

from std.sys import argv, exit

from hostkeeper_launchd.device_check import run_device


def main():
    var args = argv()
    var work = String(args[1]) if len(args) > 1 else String("/var/run/hostkeeper/launchd-device")
    var jobs = String(args[2]) if len(args) > 2 else String("/var/run/hostkeeper/launchd-device/jobs")
    var launchctl = String(args[3]) if len(args) > 3 else String("/bin/launchctl")
    var done = run_device(work, jobs, launchctl)
    print(done.text, end="")
    exit(done.code)
