"""Start a pull sync on a worker, or in the API process when no worker is kept running."""

from typing import Any
from uuid import uuid4

from celery import Task
from fastapi import BackgroundTasks

from app.config import settings


def dispatch_pull_sync(task: Task, background: BackgroundTasks, **kwargs: Any) -> str:
    """Return the id of the queued task, or of the run that starts once the response is sent.

    The task body is the same either way: the provider lease, the live cursor and the sync run
    events all come from it, so a caller follows both through the sync run endpoints.
    """
    if not settings.inline_pull_sync:
        return task.delay(**kwargs).id
    background.add_task(task, **kwargs)
    return str(uuid4())
