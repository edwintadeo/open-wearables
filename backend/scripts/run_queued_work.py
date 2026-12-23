"""Run what a paused worker and beat left behind, then stop: queued tasks and periodic upkeep.

Started by cloud-run-daily.sh next to a worker. It never queues the periodic provider pull:
in this mode a provider is read only when someone asks for it.
"""

import logging
import sys
import time
from collections.abc import Callable, Iterator
from datetime import datetime, timedelta, timezone

from celery import Celery
from celery.schedules import crontab

from app.constants.celery_tasks import CeleryTask
from app.integrations.redis_client import get_redis_client
from app.main import celery_app

logger = logging.getLogger("run_queued_work")

NEVER_QUEUED = {CeleryTask.SYNC_ALL_USERS, CeleryTask.SEND_TELEMETRY_PING}
POLL_SECONDS = 5
IDLE_CHECKS = 3
WORKER_START_SECONDS = 120
DEADLINE_SECONDS = 20 * 60  # the job itself is stopped at 30 minutes


def upkeep(app: Celery, today: datetime) -> Iterator[tuple[str, dict]]:
    """Beat's entries that a daily run owes, leaving out those tied to another day of the month."""
    for entry in app.conf.beat_schedule.values():
        if entry["task"] in NEVER_QUEUED:
            continue
        schedule = entry["schedule"]
        if isinstance(schedule, crontab) and today.day not in schedule.day_of_month:
            continue
        yield entry["task"], entry


def is_idle(app: Celery, queues: list[str]) -> bool:
    """True when nothing waits in Redis and no worker holds a task due within this run."""
    redis = get_redis_client()
    if any(redis.llen(queue) for queue in queues):
        return False
    inspect = app.control.inspect(timeout=3)
    active, reserved, scheduled = inspect.active(), inspect.reserved(), inspect.scheduled()
    # None is a worker that did not answer, which is not the same as an idle one.
    if active is None or reserved is None or scheduled is None:
        return False
    # A retry set for much later goes back to Redis when the worker stops.
    horizon = datetime.now(timezone.utc) + timedelta(seconds=DEADLINE_SECONDS)
    due_soon = [task for tasks in scheduled.values() for task in tasks if parse_iso(task["eta"]) < horizon]
    return not (any(active.values()) or any(reserved.values()) or due_soon)


def parse_iso(value: str) -> datetime:
    moment = datetime.fromisoformat(value)
    return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)


def wait_until(check: Callable[[], bool], seconds: float, times: int = 1) -> bool:
    """Whether `check` held `times` polls in a row before the time ran out."""
    deadline = time.monotonic() + seconds
    streak = 0
    while time.monotonic() < deadline:
        streak = streak + 1 if check() else 0
        if streak >= times:
            return True
        time.sleep(POLL_SECONDS)
    return False


def main(queues: list[str]) -> int:
    if not wait_until(lambda: bool(celery_app.control.ping(timeout=3)), WORKER_START_SECONDS):
        logger.error("No worker answered; queued work left untouched")
        return 1
    sent = {
        name: celery_app.send_task(
            name, args=entry.get("args", ()), kwargs=entry.get("kwargs", {}), **entry.get("options", {})
        )
        for name, entry in upkeep(celery_app, datetime.now(timezone.utc))
    }
    if not wait_until(lambda: is_idle(celery_app, queues), DEADLINE_SECONDS, IDLE_CHECKS):
        logger.error("Work still pending at the deadline; it stays queued for the next run")
        return 1
    # The switch to this mode trusts the exit code, so failed upkeep must not look like a good run.
    if failed := [name for name, result in sent.items() if result.failed()]:
        logger.error("Upkeep failed: %s", ", ".join(failed))
        return 1
    logger.info("Queued work finished")
    return 0


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    sys.exit(main(sys.argv[1].split(",")))
