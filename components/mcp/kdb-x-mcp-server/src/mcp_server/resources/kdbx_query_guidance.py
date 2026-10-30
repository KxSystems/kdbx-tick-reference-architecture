import logging
from pathlib import Path

logger = logging.getLogger(__name__)


def kdbx_query_guidance_impl() -> str:
    path = Path(__file__).with_name("kdbx_query_guidance.txt")
    with open(path, 'r', encoding='utf-8') as file:
        return file.read()


def register_resources(mcp_server):
    @mcp_server.resource("file://guidance/kdbx-queries")
    async def kdbx_query_guidance() -> str:
        """
        Guidance for the KDB-X platform tools (kdbx_query and kdbx_search):
        param shapes, worked examples, when to use which, and the safety
        guarantees enforced at the gateway.
        """
        return kdbx_query_guidance_impl()
    return ['file://guidance/kdbx-queries']
