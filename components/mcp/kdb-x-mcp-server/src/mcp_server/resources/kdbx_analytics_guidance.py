import logging
from pathlib import Path

logger = logging.getLogger(__name__)


def kdbx_analytics_guidance_impl() -> str:
    path = Path(__file__).with_name("kdbx_analytics_guidance.txt")
    with open(path, 'r', encoding='utf-8') as file:
        return file.read()


def register_resources(mcp_server):
    @mcp_server.resource("file://guidance/kdbx-content-analytics")
    async def kdbx_analytics_guidance() -> str:
        """Generic structured, annotation and text retrieval workflow."""
        return kdbx_analytics_guidance_impl()
    return ['file://guidance/kdbx-content-analytics']
