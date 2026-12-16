#!/usr/bin/env python3
"""Ensure the 'svix' database exists, creating it if necessary.

Runs before migrations so that svix-server can connect on first deploy.
Uses autocommit because CREATE DATABASE cannot run inside a transaction.
"""

import logging

import psycopg
import psycopg.errors
from psycopg.conninfo import make_conninfo

from app.config import settings
from app.utils.structured_logging import get_logger

logger = get_logger("app.scripts.create_svix_db")


def create_svix_db() -> None:
    if not settings.outgoing_webhooks_enabled:
        logger.info("Outgoing webhooks disabled — skipping svix database creation.")
        return
    dsn = make_conninfo("", **settings.db_connection_kwargs)
    try:
        with psycopg.connect(dsn, autocommit=True) as conn:
            try:
                conn.execute("CREATE DATABASE svix")
                logger.info("Created 'svix' database.")
            except psycopg.errors.DuplicateDatabase:
                logger.info("Svix database already exists, skipping.")
    except Exception as e:
        # Best-effort: never block app boot (e.g. managed Postgres without CREATEDB).
        # A real connectivity problem still surfaces at the next alembic step.
        logger.warning("Could not ensure 'svix' database - continuing without it.", exc_info=e)


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="[%(asctime)s - %(name)s] (%(levelname)s) %(message)s")
    create_svix_db()
