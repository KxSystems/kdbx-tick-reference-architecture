# This file implements Embeddings Provider classes

import asyncio
import logging
import os
from typing import Any, Dict, Type
from collections import Counter
from functools import lru_cache
from abc import ABC, abstractmethod

logger = logging.getLogger(__name__)

# ---- Base Embedding Provider Interface ----
class EmbeddingProvider(ABC):
    @abstractmethod
    async def dense_embed(self, text: str, model_name: str) -> list[float]:
        """
        Encode text using the specified model.

        Args:
            text: Text to encode
            model_name: Specific model to use

        Returns:
           List[float]: Text embedding as a list of floats
        """

        pass

    @abstractmethod
    async def sparse_embed(self, text: str, model_name: str) -> Dict[str, int]:
        """
        Generate sparse embeddings (token counts) for text using the specified model.

        Args:
            text: Text to encode
            model_name: Specific model to use

        Returns:
           Dict[str, int]: Dictionary mapping token IDs to their counts
        """
        pass

    def cleanup_embedding_model(self):
        # Cleanup model from cache. Override if concrete provider is using lru cache.
        pass

# ---- Registry ----
PROVIDER_REGISTRY: Dict[str, Type[EmbeddingProvider]] = {}

def register_provider(name: str):
    def wrapper(cls):
        PROVIDER_REGISTRY[name] = cls
        return cls
    return wrapper

# ---- Provider Factory ----
def get_provider(name: str) -> EmbeddingProvider:
    cls = PROVIDER_REGISTRY.get(name)
    if not cls:
        raise ValueError(f"Unknown provider: {name}")
    return cls()


#----------------------------------------------------------------------#
#   Global Model Caches
#----------------------------------------------------------------------#
@lru_cache(maxsize=10)
def _get_openai_model():
    """Global cached OpenAI client"""
    try:
        from openai import AsyncOpenAI
    except ImportError:
        raise ImportError("openai not installed. Add it in the pyproject.toml")
    
    logger.info("Setting up OpenAI client")
    return AsyncOpenAI()

@lru_cache(maxsize=10)
def _get_sentence_transformer_model(model_name: str):
    """Global cached SentenceTransformer model"""
    try:
        from sentence_transformers import SentenceTransformer
    except ImportError:
        raise ImportError("sentence_transformers not installed. Add it in the pyproject.toml")

    logger.info(f"Loading SentenceTransformer model: {model_name}")
    return SentenceTransformer(model_name)


#----------------------------------------------------------------------#
#   Implementation of Embedding Providers
#----------------------------------------------------------------------#
@register_provider("openai")
class OpenAIProvider(EmbeddingProvider):

    def get_model(self):
        return _get_openai_model()

    # dense_embed implementation
    async def dense_embed(self, text: str, model_name: str) -> list[float]:
        model = self.get_model()
        embedding = (await model.embeddings.create(
                model=model_name,
                input=text
            )).data[0].embedding

        return embedding

    # sparse_embed implementation
    async def sparse_embed(self, text: str, model_name: str) -> Dict[str, int]:
        try:
            import tiktoken
        except ImportError:
            raise ImportError(
                "tiktoken required for OpenAI sparse embeddings is not installed."
                "Add it in the pyproject.toml"
            )

        def tokenize_and_count():
            try:
                encoding = tiktoken.encoding_for_model(model_name)
            except KeyError:
                logger.warning(f"Unknown model {model_name}")
            token_ids = encoding.encode(text)
            return dict(Counter(token_ids))

        token_counts = await asyncio.to_thread(tokenize_and_count)
        return token_counts

    # override cleanup function for lru_cache usage
    def cleanup_embedding_model(self):
        return self.get_model().cache_clear()


@register_provider("sentence_transformers")
class SentenceTransformerProvider(EmbeddingProvider):

    def get_model(self, model_name: str):
        return _get_sentence_transformer_model(model_name)

    # dense_embed implementation
    async def dense_embed(self, text: str, model_name: str) -> list[float]:
        model = self.get_model(model_name)
        embedding = await asyncio.to_thread(model.encode, text)
        return embedding.tolist()

    # sparse_embed implementation
    async def sparse_embed(self, text: str, model_name: str) -> Dict[str, int]:
        def tokenize_and_count():
            if hasattr(model, 'tokenizer') and model.tokenizer is not None:
                tokens = model.tokenizer.tokenize(text)
                token_ids = model.tokenizer.convert_tokens_to_ids(tokens)
                return dict(Counter(token_ids))
        model = self.get_model(model_name)
        token_counts = await asyncio.to_thread(tokenize_and_count)
        return token_counts

    # override cleanup function for lru_cache usage
    def cleanup_embedding_model(self):
        return self.get_model().cache_clear()


#----------------------------------------------------------------------#
#   Preloading Function
#----------------------------------------------------------------------#
async def preload_models_from_config(embedding_csv_path: str):
    """
    Preload all models defined in the embeddings configuration to avoid first-request delays.
    """
    try:
        import pandas as pd
        df = pd.read_csv(embedding_csv_path)
        
        unique_configs = df[['embedding_provider', 'embedding_model']].drop_duplicates()
        sparse_configs = df[['sparse_tokenizer_provider', 'sparse_tokenizer_model']].dropna().drop_duplicates()
        
        logger.info("Preloading embedding models...")
        
        # Preload dense embedding models
        for _, row in unique_configs.iterrows():
            provider_name = row['embedding_provider']
            model_name = row['embedding_model']
            
            try:
                provider = get_provider(provider_name)
                if hasattr(provider, 'get_model'):
                    if provider_name == "sentence_transformers":
                        _ = provider.get_model(model_name)
                    else:
                        _ = provider.get_model()
                logger.info(f"Preloaded {provider_name}:{model_name}")
            except Exception as e:
                logger.warning(f"Failed to preload {provider_name}:{model_name} - {e}")
        
        # Preload sparse tokenizer models  
        for _, row in sparse_configs.iterrows():
            provider_name = row['sparse_tokenizer_provider'] 
            model_name = row['sparse_tokenizer_model']
            
            if pd.isna(provider_name) or pd.isna(model_name):
                continue
                
            try:
                provider = get_provider(provider_name)
                if hasattr(provider, 'get_model'):
                    if provider_name == "sentence_transformers":
                        _ = provider.get_model(model_name)
                    else:
                        _ = provider.get_model()
                logger.info(f"Preloaded sparse tokenizer {provider_name}:{model_name}")
            except Exception as e:
                logger.warning(f"Failed to preload sparse tokenizer {provider_name}:{model_name} - {e}")

        logger.info("Model preloading completed")

    except Exception as e:
        logger.error(f"Error during model preloading: {e}")


def warm_kdbx_shared_model():
    """Warm the KDBX shared dense model + tokenizer that the search tools
    actually call (kdbx_search / kdbx_hybrid_search). These use their own
    lru_cache getters keyed on EMBED_MODEL, separate from the CSV provider
    registry — without this they'd lazy-load on the first query.

    Deliberately NOT gated on the server-side `.ai` check: kdbx_search embeds
    the query *locally in Python* and sends the vector to the HDB via GW, so
    it works even when the MCP server points at a GW that has no kx.ai loaded
    (the common deployment). Gating this on `.ai` was why the warm-up was
    silently skipped and the model loaded lazily on the first search."""
    if not os.environ.get("EMBED_MODEL", "").strip():
        logger.warning("EMBED_MODEL not set — skipping KDBX shared model warm-up")
        return
    try:
        _ = _kdbx_st_model()
        _ = _kdbx_tokenizer()
        logger.info("Preloaded KDBX shared dense model + tokenizer")
    except Exception as e:
        logger.warning(f"Failed to preload KDBX shared model/tokenizer - {e}")



@lru_cache(maxsize=4)
def _kdbx_st_model():
    try:
        from sentence_transformers import SentenceTransformer
    except ImportError:
        raise ImportError("sentence_transformers not installed.")
    model_name = os.environ.get("EMBED_MODEL", "").strip()
    if not model_name:
        raise RuntimeError(
            "EMBED_MODEL is not set — required for dense embedding on the MCP side."
        )
    kwargs: Dict[str, Any] = {"trust_remote_code": True}
    dims = os.environ.get("EMBED_DIMS", "").strip()
    if dims:
        kwargs["truncate_dim"] = int(dims)
    # Default to GPU when available, else CPU; explicit EMBED_DEVICE wins.
    device = os.environ.get("EMBED_DEVICE", "").strip()
    if not device:
        try:
            import torch
            device = "cuda" if torch.cuda.is_available() else "cpu"
        except Exception:
            device = "cpu"
    kwargs["device"] = device
    logger.info(f"Loading SentenceTransformer (KDBX shared): {model_name} kwargs={kwargs}")
    return SentenceTransformer(model_name, **kwargs)


@lru_cache(maxsize=4)
def _kdbx_tokenizer():
    try:
        from transformers import AutoTokenizer
    except ImportError:
        raise ImportError("transformers not installed.")
    model_name = os.environ.get("EMBED_MODEL", "").strip()
    if not model_name:
        raise RuntimeError(
            "EMBED_MODEL is not set — required for BM25 tokenization on the MCP side."
        )
    logger.info(f"Loading AutoTokenizer (KDBX shared): {model_name}")
    return AutoTokenizer.from_pretrained(model_name, trust_remote_code=True)


async def kdbx_embed_query(query: str) -> list[float]:
    prefix = os.environ.get("EMBED_QUERY_PREFIX", "")
    text = f"{prefix}{query}"
    model = _kdbx_st_model()
    vec = await asyncio.to_thread(model.encode, text, normalize_embeddings=True)
    return vec.tolist()


async def kdbx_tokenize_query(query: str) -> Counter:
    tok = _kdbx_tokenizer()
    ids = await asyncio.to_thread(
        lambda: tok(query, add_special_tokens=False)["input_ids"]
    )
    return Counter(ids)