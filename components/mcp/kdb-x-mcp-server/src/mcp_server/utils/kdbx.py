import logging
from contextlib import contextmanager, asynccontextmanager
import pykx as kx
from typing import Optional
from mcp_server.settings import KDBConfig
from mcp_server.server import app_settings

db_config = app_settings.db
logger = logging.getLogger(__name__)


def get_kdb_connection(config: Optional[KDBConfig] = None) -> kx.QConnection:
    if config is None:
        config = db_config

    retry = config.retry
    last_err: Optional[Exception] = None

    for attempt in range(1, retry + 1):
        try:
            conn = kx.SyncQConnection(
                host=config.host,
                port=config.port,
                username=config.username,
                password=config.password.get_secret_value(),
                timeout=config.timeout,
                reconnection_attempts=config.retry,
                tls=config.tls,
            )
            logger.debug(f"Opened KDB-X connection to {config.host}:{config.port}")
            return conn
        except Exception as e:
            last_err = e
            logger.warning(f"KDB-X connectivity attempt {attempt}/{retry} failed: {e}")

    logger.error(f"Failed to connect to KDB at {config.host}:{config.port}")
    raise last_err if last_err else RuntimeError("KDB-X connect failed")


@contextmanager
def kdbx_connection(config: Optional[KDBConfig] = None):
    conn = get_kdb_connection(config)
    try:
        yield conn
    finally:
        try:
            conn.close()
        except Exception as e:
            logger.warning(f"Error closing KDB-X connection: {e}")


class _SyncAsAsync:
    """Adapt a SyncQConnection to the AsyncQConnection call surface so the
    TLS branch of async_kdbx_connection can yield a single shape. Each call
    blocks the event loop for its round-trip — see async_kdbx_connection."""

    def __init__(self, conn: kx.SyncQConnection):
        self._conn = conn

    async def __call__(self, *args, **kwargs):
        return self._conn(*args, **kwargs)

    async def close(self):
        self._conn.close()


@asynccontextmanager
async def async_kdbx_connection(config: Optional[KDBConfig] = None):
    """Open a fresh q connection per call, async-shaped for callers.

    TLS off: AsyncQConnection on the event loop with non-blocking sockets —
    concurrent MCP tool calls parallelise through the gateway's deferred-sync
    chain.

    TLS on: pykx's AsyncQConnection doesn't support TLS, so fall back to
    SyncQConnection wrapped to expose the same `await conn(...)` / `await
    conn.close()` shape. Each call blocks the event loop for its round-trip,
    so concurrent tool calls serialise. asyncio.to_thread isn't a free win
    here — SyncQConnection hits nosocket errors from worker threads unless
    PYKX_THREADING=1, and even then pykx's runtime thread serialises calls.
    """
    if config is None:
        config = db_config

    if config.tls:
        sync_conn = get_kdb_connection(config)
        conn = _SyncAsAsync(sync_conn)
    else:
        # AsyncQConnection does not accept `timeout=` (pykx warns); rely on GW's
        # query-level timeout (REQ_TIMEOUT, from QUERY_TIMEOUT in .env).
        conn = await kx.AsyncQConnection(
            host=config.host,
            port=config.port,
            username=config.username,
            password=config.password.get_secret_value(),
            tls=config.tls,
        )
    try:
        yield conn
    finally:
        try:
            await conn.close()
        except Exception as e:
            logger.warning(f"Error closing async KDB-X connection: {e}")
