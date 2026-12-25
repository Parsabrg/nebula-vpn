"""Periodic supervision, and the reason it is periodic rather than event-driven.

Nothing in this deployment reported a fault until a person noticed one. A bad
config restarted Hysteria2 25,126 times, XHTTP advertised a dead endpoint from
the day it was written, and a certificate expired -- all while every unit read
as active.

`OnFailure=` handles part of that and cannot handle the rest, which is why both
exist:

- A crash loop never reaches `failed`. The start-rate limit on nebula-xray and
  nebula-hysteria is deliberately huge, because restarts are also how config is
  applied, so a unit restarting every fifteen seconds forever never trips it
  and never enters a failed state for OnFailure to catch.
- A timer that stops firing produces no failure at all. There is no event; the
  absence is the fault, and only something asking can see it.
- A certificate expiring is not a unit failure either.

That last class is why this matters more than it did before the revocation
cascade landed. Revoking a device now marks its credentials REVOKING and hands
them to nebula-reconcile.timer to remove from the server. If that timer quietly
stops, revocations stop completing and access continues indefinitely, while
every screen shows the device as revoked. A background repair job became a
load-bearing security control, so it needs a dead man's switch.
"""

import asyncio
import json
import os
import subprocess
import sys
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path

from nebula_agent import security_check
from nebula_agent.alerting import (
    AlertNotSent,
    Mailer,
    SmtpMailer,
    mailer_for,
    ping_dead_man_switch,
)
from nebula_agent.api.v1_security import Finding, saved_traffic_limit, write_findings
from nebula_agent.drivers.xray import _SYSTEMCTL_BINARY
from nebula_agent.preflight import (
    check_advertised_endpoints,
    check_units_are_not_crash_looping,
)
from nebula_agent.settings import Settings, get_settings

_JOURNALCTL_BINARY = "/usr/bin/journalctl"
_DOCKER_BINARY = "/usr/bin/docker"
_OPENSSL_BINARY = "/usr/bin/openssl"

# How stale a timer's last run may be before it counts as stopped. Generous
# multiples of each cadence: the point is to catch a timer that has stopped,
# not to wake someone because a sweep ran a few minutes late.
_RECONCILE_MAX_AGE = timedelta(hours=1)  # fires every 15 minutes
_BACKUP_MAX_AGE = timedelta(hours=36)  # fires daily, with up to 30m of jitter

# Certbot renews at 30 days remaining, so anything under 14 means renewal has
# been failing for a fortnight with nobody told.
_CERT_WARN_DAYS = 14

_UNIT_ALERTS = Path("/run/nebula-alert")
_UNIT_ALERT_EVERY = timedelta(hours=1)

_UNITS = ("nebula-vpn-agent", "nebula-xray", "nebula-hysteria")

# Containers whose failure produces no event anywhere else. `usage` enforces
# traffic allowances and ends lapsed or revoked access every fifteen seconds;
# Docker restarts it if it exits, and marks it unhealthy if it stops finishing
# passes, but neither reaches a person. The API has its own checks: the
# advertised endpoints stop answering when it is down.
#
# `worker` is here for the same reason: it delivers every activation and
# password-reset email, and a worker wedged on a provider that never answers
# looks exactly like one with nothing to send. Nobody notices until somebody
# cannot get into their account.
_CONTAINERS = ("nebula-production-usage-1", "nebula-production-worker-1")
_TIMERS = {
    "nebula-reconcile.timer": _RECONCILE_MAX_AGE,
    "nebula-backup.timer": _BACKUP_MAX_AGE,
}


@dataclass(frozen=True, slots=True)
class Problem:
    subject: str
    detail: str


def _run(argv: list[str], timeout: float = 15) -> subprocess.CompletedProcess[str] | None:
    try:
        return subprocess.run(  # noqa: S603 - fixed binaries, no shell, literal args
            argv, capture_output=True, text=True, timeout=timeout, check=False
        )
    except (OSError, subprocess.SubprocessError):
        return None


def _systemctl(*args: str) -> str | None:
    result = _run([_SYSTEMCTL_BINARY, *args])
    if result is None or result.returncode != 0:
        return None
    return result.stdout.strip()


def _journal_tail(unit: str, lines: int = 20) -> str:
    result = _run([_JOURNALCTL_BINARY, "-u", unit, "-n", str(lines), "--no-pager"])
    if result is None:
        return "(journal unavailable)"
    return result.stdout.strip() or "(no journal output)"


def check_timers_are_still_firing(now: datetime) -> list[Problem]:
    """A timer that stopped is silent by nature, so it has to be asked."""

    problems: list[Problem] = []
    for timer, max_age in _TIMERS.items():
        raw = _systemctl("show", "-p", "LastTriggerUSec", "--value", timer)
        if raw is None:
            problems.append(
                Problem(f"{timer} could not be queried", "systemctl show failed for this timer")
            )
            continue
        if not raw or raw in {"0", "n/a"}:
            # Just installed: the installer runs the service itself, and the
            # timer's first turn may be hours away. Only a timer that has been
            # on longer than it may go quiet without firing is a problem; a
            # fresh install must not open with a false alarm.
            since = _parse_timestamp(
                _systemctl("show", "-p", "ActiveEnterTimestamp", "--value", timer) or ""
            )
            if since is not None and now - since <= max_age:
                continue
            problems.append(
                Problem(
                    f"{timer} has never fired",
                    "The timer is installed but has no recorded trigger. If it was "
                    "only just enabled, this clears itself on the next run.",
                )
            )
            continue
        last = _parse_timestamp(raw)
        if last is None:
            problems.append(Problem(f"{timer} timestamp was not understood", raw))
            continue
        age = now - last
        if age > max_age:
            problems.append(
                Problem(
                    f"{timer} has not fired in {age}",
                    f"Last trigger {last:%Y-%m-%d %H:%M} UTC, older than the {max_age} "
                    "this check allows.",
                )
            )
    return problems


def _parse_timestamp(raw: str) -> datetime | None:
    """systemd prints 'Thu 2026-09-04 10:15:00 UTC'."""

    cleaned = raw.split(" UTC")[0].strip()
    try:
        return datetime.strptime(cleaned, "%a %Y-%m-%d %H:%M:%S").replace(tzinfo=UTC)
    except ValueError:
        return None


def check_units_are_active() -> list[Problem]:
    problems: list[Problem] = []
    for unit in _UNITS:
        state = _systemctl("is-active", unit)
        if state != "active":
            problems.append(Problem(f"{unit} is {state or 'not reporting'}", _journal_tail(unit)))
    return problems


def check_containers_are_healthy() -> list[Problem]:
    """A container Docker keeps restarting, or reports unhealthy, fails
    silently: nothing else watches it.

    `starting` passes: a container that has just been recreated has not had
    time to finish a pass, and the next run looks again. A container with no
    health check passes on running alone.
    """

    problems: list[Problem] = []
    for name in _CONTAINERS:
        result = _run(
            [
                _DOCKER_BINARY,
                "inspect",
                "--format",
                "{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}",
                name,
            ]
        )
        if result is None or result.returncode != 0:
            problems.append(
                Problem(
                    f"{name} could not be found",
                    "docker inspect did not find this background service.",
                )
            )
            continue
        status, _, health = result.stdout.strip().partition(" ")
        if status != "running":
            problems.append(
                Problem(f"{name} is {status or 'not reporting'}", _docker_logs_tail(name))
            )
        elif health == "unhealthy":
            problems.append(
                Problem(
                    f"{name} is unhealthy",
                    "Its health check has not completed successfully.\n\n"
                    + _docker_logs_tail(name),
                )
            )
    return problems


def _docker_logs_tail(name: str, lines: int = 20) -> str:
    result = _run([_DOCKER_BINARY, "logs", "--tail", str(lines), name])
    if result is None:
        return "(logs unavailable)"
    # The loop prints to stdout and a crash lands on stderr.
    return (result.stdout + result.stderr).strip() or "(no log output)"


def check_certificates(settings: Settings, now: datetime) -> list[Problem]:
    """Expiry is not a unit failure, so nothing else here would notice it.

    Parsed with openssl rather than a library: this runs on the host outside
    any container, and pulling in a dependency to read a date that
    `openssl x509 -enddate` already prints is not worth the install.
    """

    cert = settings.xray_tls_cert_file
    if cert is None:
        return []
    path = Path(str(cert))
    if not path.exists():
        return [Problem(f"{path} is missing", "The TLS certificate the transports serve is gone.")]
    result = _run([_OPENSSL_BINARY, "x509", "-in", str(path), "-noout", "-enddate"])
    if result is None:
        return [Problem(f"{path} could not be read", "openssl was not runnable")]
    if result.returncode != 0:
        return [Problem(f"{path} could not be parsed", result.stderr.strip())]
    raw = result.stdout.strip().removeprefix("notAfter=")
    try:
        expires = datetime.strptime(raw, "%b %d %H:%M:%S %Y %Z").replace(tzinfo=UTC)
    except ValueError:
        return [Problem(f"{path} expiry was not understood", raw)]
    remaining = expires - now
    if remaining < timedelta(days=_CERT_WARN_DAYS):
        return [
            Problem(
                f"TLS certificate expires in {remaining.days} days",
                f"{path} is valid until {expires:%Y-%m-%d}. Certbot renews at 30 days "
                "remaining, so this means renewal has been failing.",
            )
        ]
    return []


# The control plane asks every other server's agent; it bounds each call
# itself, so this only stops a wedged container from holding the check.
_OTHER_SERVERS_TIMEOUT = 90
_API_CONTAINER = "nebula-production-api-1"


def check_other_servers() -> list[Problem]:
    """The joined servers, which have no mail of their own: the control plane
    says which it cannot reach and which have failed units. One line each,
    "<server>: <what>" (nebula-api server-problems)."""

    result = _run(
        [_DOCKER_BINARY, "exec", _API_CONTAINER, "nebula-api", "server-problems"],
        timeout=_OTHER_SERVERS_TIMEOUT,
    )
    if result is None or result.returncode != 0:
        detail = (result.stderr.strip() if result is not None else "") or "(no output)"
        return [Problem("the other servers could not be checked", detail)]
    return [
        Problem(
            f"server {line}",
            "Reported by the control plane, which asks each server's agent.\n"
            "On that server: systemctl --failed; journalctl -u <unit>.",
        )
        for line in result.stdout.splitlines()
        if line.strip()
    ]


def _interface_bytes() -> int | None:
    try:
        return security_check.interface_bytes(Path("/proc/net/dev").read_text())
    except OSError:
        return None


def check_security(settings: Settings, now: datetime) -> list[Problem]:
    """Doors a stranger could use: see nebula_agent.security_check. What it
    finds is also saved for the control plane, which mails it for a joined
    server (api/v1_security.py); the traffic limit is the admin panel's when
    the control plane has handed one over, else agent.env's."""

    alerts = Path(str(settings.alerts_dir))
    limit = saved_traffic_limit(alerts / "settings.json")
    findings = security_check.check_open_doors()
    if settings.alert_ssh_passwords:
        findings += security_check.check_ssh_passwords()
    current = _interface_bytes()
    if current is not None:
        findings += security_check.check_traffic(
            Path(settings.traffic_state_file),
            now,
            settings.alert_traffic_gb_per_day if limit is None else limit,
            current,
        )
    try:
        write_findings(
            alerts / "findings.json",
            [Finding(summary=f.summary, detail=f.detail) for f in findings],
            now,
        )
    except OSError as error:
        print(f"security findings not saved for the control plane: {error}", file=sys.stderr)
    return [Problem(finding.summary, finding.detail) for finding in findings]


async def collect_problems(settings: Settings, now: datetime) -> list[Problem]:
    problems: list[Problem] = []
    problems.extend(check_timers_are_still_firing(now))
    problems.extend(check_units_are_active())
    problems.extend(check_containers_are_healthy())
    problems.extend(check_certificates(settings, now))
    problems.extend(check_other_servers())
    problems.extend(check_security(settings, now))

    for unit, healthy, detail in await check_units_are_not_crash_looping():
        if healthy is False:
            problems.append(Problem(f"{unit} is crash looping", detail))

    for result in await check_advertised_endpoints(settings):
        if result.reachable is False:
            problems.append(
                Problem(
                    f"{result.protocol_profile_code} is advertised but does not answer",
                    f"Clients are told to dial {result.host}:{result.port} "
                    f"({result.transport}), which {result.detail}. They will report a "
                    "working tunnel and pass no traffic.",
                )
            )
    return problems


def should_send(problems: list[Problem], state_file: Path, now: datetime) -> bool:
    """Send when the set of problems changes, and once a day while it persists.

    Every run would mail every fifteen minutes for as long as something is
    wrong, and a mailbox like that gets filtered within a week -- at which
    point this is worse than no monitoring, because it looks like monitoring.
    Never re-sending is the opposite failure: a fault reported once at 3am and
    never again is one nobody acts on.

    Recovery is reported too. "It is fixed" is the other half of an alert, and
    without it the only way to learn is to go and look, which is the habit this
    exists to remove.
    """

    previous, sent_at = _read_state(state_file)
    if _fingerprint(problems) != previous:
        # A transition into healthy is worth one message; staying healthy is not.
        return bool(problems) or bool(previous)
    return bool(problems) and (sent_at is None or now - sent_at >= timedelta(days=1))


def remember_sent(problems: list[Problem], state_file: Path, now: datetime) -> None:
    """Only once the mail has gone: recorded before it, an alert the mail
    provider refused was held back for a day as already sent."""

    _write_state(state_file, _fingerprint(problems), now)


def _fingerprint(problems: list[Problem]) -> str:
    return "\n".join(sorted(problem.subject for problem in problems))


def _read_state(state_file: Path) -> tuple[str, datetime | None]:
    try:
        raw = state_file.read_text(encoding="utf-8")
    except OSError:
        return "", None
    head, _, body = raw.partition("\n")
    try:
        sent_at = datetime.fromisoformat(head)
    except ValueError:
        return body, None
    return body, sent_at


def _write_state(state_file: Path, fingerprint: str, now: datetime) -> None:
    try:
        state_file.parent.mkdir(parents=True, exist_ok=True)
        state_file.write_text(f"{now.isoformat()}\n{fingerprint}", encoding="utf-8")
    except OSError:
        # Losing the state file costs a duplicate alert, which is the right
        # way round: the alternative is suppressing a real one.
        pass


def compose(problems: list[Problem], host: str) -> tuple[str, str]:
    if not problems:
        return (
            f"[nebula] {host} recovered",
            "Every check passes again. Nothing further is needed.",
        )
    subject = f"[nebula] {host}: {problems[0].subject}"
    if len(problems) > 1:
        subject = f"[nebula] {host}: {len(problems)} problems, first is {problems[0].subject}"
    lines = [f"{len(problems)} problem(s) on {host}.", ""]
    for problem in problems:
        lines.append(f"--- {problem.subject}")
        lines.append(problem.detail)
        lines.append("")
    lines.append("Runbook: docs/runbooks/monitoring.md")
    return subject, "\n".join(lines)


def panel_alert_settings() -> dict[str, object] | None:
    """The alert settings saved in the admin panel (nebula-api alert-settings
    in the API container, on the first server only); None on a joined server,
    or when the API cannot say, and agent.env's then apply."""

    result = _run(
        [_DOCKER_BINARY, "exec", _API_CONTAINER, "nebula-api", "alert-settings"], timeout=30
    )
    if result is None or result.returncode != 0:
        return None
    try:
        value = json.loads(result.stdout)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def panel_mailer(settings: Settings, panel: dict[str, object] | None) -> Mailer | SmtpMailer | None:
    """Where alerts go: the panel's choice over agent.env's (the caller
    handles "off")."""

    if panel is None:
        return mailer_for(settings)
    recipient = panel.get("alert_email")
    to = str(recipient) if isinstance(recipient, str) else settings.alert_recipient
    mail = panel.get("mail")
    if not isinstance(mail, dict):
        if to is None or settings.alert_sender is None:
            return None
        return mailer_for(settings.model_copy(update={"alert_recipient": to}))
    if to is None:
        return None
    sender = str(mail.get("sender", ""))
    secret = str(mail.get("secret", ""))
    if mail.get("provider") == "resend":
        return Mailer(api_key=secret, sender=sender, recipient=to)
    security = mail.get("smtp_security")
    return SmtpMailer(
        host=str(mail.get("smtp_host", "")),
        port=int(str(mail.get("smtp_port", 587))),
        username=str(mail.get("smtp_username", "")) or None,
        password_file=None,
        sender=sender,
        recipient=to,
        password=secret,
        tls="tls" if security == "tls" else "starttls" if security == "starttls" else "none",
    )


def main() -> None:
    # systemctl prints timestamps in the server's own zone, and LastTriggerUSec
    # ignores --timestamp=utc: on a server set to Europe/Berlin every timer
    # read as "not understood". Its children inherit this.
    os.environ["TZ"] = "UTC"
    settings = get_settings()
    now = datetime.now(UTC)
    problems = asyncio.run(collect_problems(settings, now))

    for problem in problems:
        print(f"[PROBLEM] {problem.subject}", file=sys.stderr)
    if not problems:
        print("all checks pass")

    # Before the email, and outside its success or failure. This is the report
    # that has to survive the mail path being broken, and the only one whose
    # absence is itself the alert -- so it must not sit behind a `return` that
    # a de-duplicated email would take.
    if settings.deadman_url is not None:
        ping_dead_man_switch(settings.deadman_url, healthy=not problems)
        print(f"dead man's switch pinged ({'ok' if not problems else 'fail'})")

    state_file = Path(str(settings.alert_state_file))
    if not should_send(problems, state_file, now):
        return
    subject, body = compose(problems, settings.alert_hostname)
    try:
        panel = panel_alert_settings()
        if panel is not None and panel.get("alert_email") == "off":
            print("alerts are turned off in the admin panel; not mailed")
            remember_sent(problems, state_file, now)
            return
        mailer = panel_mailer(settings, panel)
        if mailer is None:
            remember_sent(problems, state_file, now)
            raise SystemExit(
                "there is something to report but no alert recipient is configured; "
                "set NEBULA_ALERT_RECIPIENT and NEBULA_ALERT_SENDER, with "
                "NEBULA_ALERT_API_KEY_FILE or NEBULA_ALERT_SMTP_HOST"
            )
        message_id = mailer.send(subject=subject, body=body)
    except AlertNotSent as error:
        # Exit non-zero so the unit fails and OnFailure fires, which at least
        # leaves a failed unit behind. A monitor that cannot report and says
        # nothing is the exact failure mode this whole thing exists to remove.
        raise SystemExit(f"alert could not be sent: {error}") from error
    remember_sent(problems, state_file, now)
    print(f"alert sent ({message_id})")


def security_main() -> None:
    """A joined server's own check: only the security findings, saved for the
    control plane, which mails them. It sends nothing itself."""
    problems = check_security(get_settings(), datetime.now(UTC))
    for problem in problems:
        print(f"[FINDING] {problem.subject}", file=sys.stderr)
    if not problems:
        print("no security findings")


def alert_unit_main() -> None:
    """The OnFailure= entry point: report that one named unit failed.

    Takes the unit name as its only argument, because systemd expands %n into
    it. At most one mail an hour for each unit: one that is restarted and
    fails again enters `failed` every few seconds, and a mail each time used
    up the mail plan that invitations and password resets need too.
    """

    unit = sys.argv[1] if len(sys.argv) > 1 else "an unnamed unit"
    settings = get_settings()
    try:
        mailer = mailer_for(settings)
    except AlertNotSent as error:
        raise SystemExit(f"alert could not be sent: {error}") from error
    if mailer is None:
        # A joined server: the control plane asks its agent which units have
        # failed and reports them (check_other_servers on the first server).
        # Failing here too would only leave a second failed unit behind.
        print(f"{unit} failed; no alert recipient here, so the first server reports it")
        return
    now = datetime.now(UTC)
    # Under /run, the only writable path of the unit; lost at a restart, which
    # costs one more mail at most.
    sent = _UNIT_ALERTS / unit.replace("/", "_")
    _, last = _read_state(sent)
    if last is not None and timedelta(0) <= now - last < _UNIT_ALERT_EVERY:
        print(f"{unit} failed again; mailed at {last:%H:%M} UTC, next at most an hour later")
        return
    body = "\n".join(
        [
            f"{unit} entered a failed state on {settings.alert_hostname}.",
            "",
            "Last 20 journal lines:",
            "",
            _journal_tail(unit),
            "",
            "If it keeps failing, the next mail about it comes in an hour at the earliest.",
            "",
            "Runbook: docs/runbooks/monitoring.md",
        ]
    )
    try:
        message_id = mailer.send(
            subject=f"[nebula] {settings.alert_hostname}: {unit} failed", body=body
        )
    except AlertNotSent as error:
        raise SystemExit(f"alert could not be sent: {error}") from error
    _write_state(sent, unit, now)
    print(f"alert sent ({message_id})")


if __name__ == "__main__":
    main()
